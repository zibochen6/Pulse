import Foundation
import UserNotifications
import XCTest

@testable import Pulse

@MainActor
final class ResourceMonitorTests: XCTestCase {
  private func raw(
    _ pid: Int32, _ parent: Int32, start: UInt64 = 1, uid: UInt32 = 501,
    seconds: Double? = 0, bytes: UInt64? = 0
  ) -> ResourceRawProcess {
    ResourceRawProcess(
      id: .init(pid: pid, start: start, uid: uid), parent: parent,
      name: "worker", path: "/test/worker", cpuSeconds: seconds, memory: 512, read: bytes,
      written: bytes)
  }

  private func host(_ rows: [ResourceRawProcess], ticks: UInt64) -> ResourceRawSample {
    ResourceRawSample(
      busyTicks: ticks / 2, totalTicks: ticks, memory: 5000,
      pressure: .normal, processes: rows)
  }

  private func frame(
    _ id: UInt64, cpu: Double? = 91, pressure: ResourcePressure = .normal,
    gap: Bool = false
  ) -> ResourceFrame {
    let usage = ResourceUsage(
      cpu: cpu, memory: 100, read: 0, written: 0, download: nil, upload: nil)
    let target = ResourceProcess(
      id: raw(9, 1).id, name: "worker", path: "/test/worker",
      app: nil, usage: usage)
    return ResourceFrame(
      id: id, date: Date(timeIntervalSince1970: Double(id) / 1000),
      usage: usage, pressure: pressure, processes: [target], networkUpdated: nil, gap: gap)
  }

  func testGroupUsesContemporaneousAncestryAndIndependentRates() throws {
    var reducer = ResourceReducer()
    let apps: [Int32: ResourceApplication] = [
      11: .init(name: "Test App", bundleID: "test", path: "/test/worker")
    ]
    let t = Date()
    let first = reducer.reduce(
      host([raw(11, 1), raw(21, 11), raw(32, 21)], ticks: 100),
      network: .empty, applications: apps, time: 0, date: t)
    XCTAssertTrue(first.gap)
    XCTAssertNil(first.usage.cpu)
    XCTAssertNil(first.usage.read)
    let items = [
      raw(11, 1, seconds: 1, bytes: 200), raw(21, 11, seconds: 3, bytes: 1024),
      raw(32, 21, seconds: nil, bytes: nil), raw(44, 1), raw(45, 11, uid: 502),
    ]
    let traffic = ResourceNetworkSample(
      download: 100, upload: 300,
      processes: [21: .init(download: 100, upload: 300)], lastUpdate: t)
    let next = reducer.reduce(
      host(items, ticks: 200), network: traffic, applications: apps,
      time: 2000, date: t)
    XCTAssertEqual(next.usage.cpu, 50)
    XCTAssertEqual(next.usage.memory, 5000)
    XCTAssertEqual(next.processes.first?.usage.memory, 512)
    XCTAssertEqual(next.usage.written, 612)
    let grouped = next.rows(grouped: true)
    XCTAssertEqual(grouped.count, 3)
    let app = try XCTUnwrap(grouped.first { $0.target.isApp })
    XCTAssertEqual(app.children.count, 3)
    XCTAssertEqual(app.usage.cpu, 200)
    XCTAssertEqual(app.usage.memory, 1536)
    XCTAssertEqual(app.usage.download, 100)
    XCTAssertEqual(app.usage.upload, 300)
    XCTAssertTrue(app.usage.partial)
    XCTAssertEqual(next.rows(grouped: false).count, 5)
    XCTAssertEqual(first.rows(grouped: true).count, 1)
  }

  func testByteDistinctPathsDoNotInheritReadingsOrOldLabels() throws {
    var reducer = ResourceReducer()
    func sample(_ name: String, _ tick: UInt64) throws -> ResourceProcess {
      let row = ResourceRawProcess(
        id: raw(42, 1).id, parent: 1, name: name, path: "/app/" + name,
        cpuSeconds: Double(tick), memory: 128, read: tick, written: tick)
      let frame = reducer.reduce(
        host([row], ticks: tick), network: .empty, applications: [:],
        time: tick * 1_000, date: Date())
      return try XCTUnwrap(frame.processes.first)
    }
    _ = try sample("café", 1)
    let decomposed = "cafe\u{301}"
    let changed = try sample(decomposed, 2)
    XCTAssertEqual(Array(changed.path.utf8), Array(("/app/" + decomposed).utf8))
    XCTAssertEqual(Array(changed.name.utf8), Array(decomposed.utf8))
    XCTAssertNil(changed.usage.cpu)
    XCTAssertNil(changed.usage.read)
    XCTAssertEqual(try sample(decomposed, 3).usage.read, 1)
  }

  func testRestartCountersPIDReuseAndSleepInvalidateDeltas() throws {
    var reducer = ResourceReducer()
    let net = ResourceNetworkSample(
      download: nil, upload: nil,
      processes: [10: .init(download: 10, upload: 20)], lastUpdate: Date())
    func sample(_ time: UInt64, _ start: UInt64, _ bytes: UInt64) -> ResourceFrame {
      let rows = [raw(10, 1, start: start, seconds: Double(bytes), bytes: bytes)]
      return reducer.reduce(
        host(rows, ticks: time), network: net, applications: [:],
        time: time, date: Date())
    }
    let original = sample(0, 1, 500)
    let reset = sample(1000, 1, 100)
    XCTAssertNil(reset.processes.first?.usage.read)
    let replacement = sample(2000, 2, 1000)
    XCTAssertNil(replacement.processes.first?.usage.cpu)
    XCTAssertNil(replacement.processes.first?.usage.download)
    let wake = sample(22_000, 2, 2000)
    XCTAssertTrue(wake.gap)
    XCTAssertNil(wake.usage.cpu)
    XCTAssertNil(wake.usage.written)
    let c = ResourceController(preview: [original, replacement, wake])
    XCTAssertNil(c.live(try XCTUnwrap(original.processes.first).id))
    XCTAssertNotNil(c.live(try XCTUnwrap(replacement.processes.first).id))
  }

  func testWindowExpiresAtFiveMinutesEvenWithoutIntermediateSamples() {
    var history = ResourceHistory()
    for id: UInt64 in [0, 1000, 30_000, 60_000, 60_000, 299_999] { history.append(frame(id)) }
    XCTAssertEqual(history.frames.count, 5)
    history.append(frame(300_000))
    XCTAssertEqual(history.frames.first?.id, 1000)
    history.append(frame(615_000))
    XCTAssertEqual(history.frames.map(\.id), [615_000])
  }

  func testAlertsOnlyOpenMonitorForResourceNotificationClick() {
    XCTAssertTrue(
      ClipNotifications.opensResourceMonitor(
        identifier: ResourceAlert.identifier, action: UNNotificationDefaultActionIdentifier))
    for other in ["pulse-route", "clip-folder", "clip-review"] {
      XCTAssertFalse(
        ClipNotifications.opensResourceMonitor(
          identifier: other, action: UNNotificationDefaultActionIdentifier))
    }
    XCTAssertFalse(
      ClipNotifications.opensResourceMonitor(
        identifier: ResourceAlert.identifier, action: UNNotificationDismissActionIdentifier))
  }

  func testSustainedAlertCooldownResetsAndGaps() {
    var policy = ResourceAlertPolicy()
    XCTAssertNil(policy.update(frame(0)))
    XCTAssertNil(policy.update(frame(59_999)))
    XCTAssertNil(policy.update(frame(60_000, cpu: 90)))
    XCTAssertNil(policy.update(frame(61_000)))
    XCTAssertEqual(policy.update(frame(121_000)), .cpu)
    XCTAssertNil(policy.update(frame(122_000)))
    XCTAssertNil(policy.update(frame(1_020_999)))
    XCTAssertEqual(policy.update(frame(1_021_000)), .cpu)
    XCTAssertNil(policy.update(frame(1_022_000, cpu: nil, pressure: .critical)))
    XCTAssertNil(policy.update(frame(1_082_000, cpu: nil, pressure: .critical, gap: true)))
    policy.resetDuration()
    XCTAssertNil(policy.update(frame(1_142_000, cpu: nil, pressure: .critical)))
    XCTAssertEqual(policy.update(frame(1_202_000, cpu: nil, pressure: .critical)), .memory)
  }

  func testExitRequiresMatchingLiveIdentityAndSeparateForceDecision() async throws {
    let snapshot = frame(10)
    let target = try XCTUnwrap(snapshot.processes.first)
    var requests = [Bool]()
    var gone = false
    let c = ResourceController(
      preview: [snapshot],
      send: { _, force in
        requests.append(force)
        return nil
      }, exited: { _ in gone }, protection: { _ in nil })
    c.request(target, force: true)
    XCTAssertTrue(requests.isEmpty)
    let wrong = ResourceProcess(
      id: target.id, name: target.name, path: "/different",
      app: nil, usage: target.usage)
    c.request(wrong, force: false)
    XCTAssertEqual(c.action, .failed("Process identity could not be verified."))
    XCTAssertTrue(requests.isEmpty)
    c.request(target, force: false)
    XCTAssertEqual(c.action, .waiting(target))
    c.dismissAction()
    c.request(target, force: true)
    XCTAssertEqual(requests, [false])
    c.request(target, force: false)
    for _ in 0..<80 where c.action == .waiting(target) {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(c.action, .unresponsive(target))
    XCTAssertEqual(requests, [false, false])
    c.request(target, force: true)
    gone = true
    for _ in 0..<20 where c.action == .waiting(target) {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(c.action, .exited("worker"))
    XCTAssertEqual(requests, [false, false, true])
  }

  func testBlockedProcessNeverReachesExecution() throws {
    let snapshot = frame(0)
    let c = ResourceController(
      preview: [snapshot],
      send: { _, _ in
        XCTFail("Protected process was sent an exit request")
        return nil
      }, protection: { _ in "Protected process" })
    c.request(try XCTUnwrap(snapshot.processes.first), force: false)
    XCTAssertEqual(c.action, .failed("Protected process"))
  }
}

final class ResourceSampleValueTests: XCTestCase {
  func testLabelsCheckPathBytesAndFallBackToTheCurrentKernelName() {
    let prior = ResourceRawProcess(
      id: .init(pid: 8, start: 17, uid: 501), parent: 1, name: "café", path: "/app/café",
      cpuSeconds: nil, memory: nil, read: nil, written: nil)
    let stable = ResourceNative.labels(path: "/app/café", name: "worker", prior: prior)
    XCTAssertEqual(stable.name, prior.name)
    XCTAssertEqual(stable.path, prior.path)
    let moved = ResourceNative.labels(path: "/bin/new", name: "worker", prior: prior)
    XCTAssertEqual(moved.name, "new")
    let decomposed = "/app/cafe\u{301}"
    let changed = ResourceNative.labels(path: decomposed, name: "worker", prior: prior)
    XCTAssertEqual(Array(changed.path.utf8), Array(decomposed.utf8))
    let invalid: [CChar] = [-1, 0]
    let missing = ResourceNative.labels(path: invalid, name: "worker", prior: prior)
    XCTAssertEqual(missing.path, "")
    XCTAssertEqual(missing.name, "worker")
    XCTAssertEqual(ResourceNative.labels(path: "", name: "kernel", prior: prior).name, "kernel")
  }

  func testOptionalReadingsPreservePresencePrecisionAndHashing() {
    var values = Set<ResourceUsage>()
    for mask in 0..<64 {
      func field(_ index: Int, _ value: Double) -> Double? {
        mask & (1 << index) == 0 ? nil : value
      }
      let usage = ResourceUsage(
        cpu: field(0, 0), memory: field(1, -0.0), read: field(2, 1.nextUp),
        written: field(3, .greatestFiniteMagnitude), download: field(4, .leastNonzeroMagnitude),
        upload: field(5, .infinity))
      XCTAssertEqual(usage.cpu, field(0, 0))
      XCTAssertEqual(usage.memory?.bitPattern, field(1, -0.0)?.bitPattern)
      XCTAssertEqual(usage.read, field(2, 1.nextUp))
      XCTAssertEqual(usage.written, field(3, .greatestFiniteMagnitude))
      XCTAssertEqual(usage.download, field(4, .leastNonzeroMagnitude))
      XCTAssertEqual(usage.upload, field(5, .infinity))
      XCTAssertTrue(values.insert(usage).inserted)
    }
    let nan = Double(bitPattern: 0x7ff8_0000_0000_0123)
    let reading = ResourceUsage(
      cpu: nan, memory: nil, read: nil, written: nil, download: nil, upload: nil)
    XCTAssertEqual(reading.cpu?.bitPattern, nan.bitPattern)
  }

  func testOwnersCompareByContentAndTotalsKeepMissingColumns() {
    let identity = ResourceIdentity(pid: 8, start: 17, uid: 501)
    let app = ResourceApp(id: identity, name: "App", bundleID: "com.example")
    let copy = ResourceApp(id: identity, name: "App", bundleID: "com.example")
    XCTAssertEqual(Set([app, copy]).count, 1)
    XCTAssertNotEqual(app, ResourceApp(id: identity, name: "Changed", bundleID: app.bundleID))
    XCTAssertNotEqual(app, ResourceApp(id: identity, name: app.name, bundleID: nil))
    func process(_ owner: ResourceApp, _ usage: ResourceUsage) -> ResourceProcess {
      ResourceProcess(id: identity, name: "p", path: "/p", app: owner, usage: usage)
    }
    let first = ResourceUsage(cpu: 0, memory: nil, read: 1, written: nil, download: 3, upload: nil)
    let last = ResourceUsage(cpu: nil, memory: 4, read: 5, written: nil, download: 0, upload: 6)
    XCTAssertEqual(process(app, first), process(copy, first))
    XCTAssertEqual(
      ResourceUsage.sum([process(app, first), process(copy, last)]),
      ResourceUsage(cpu: 0, memory: 4, read: 6, written: nil, download: 3, upload: 6, partial: true)
    )
  }
}
