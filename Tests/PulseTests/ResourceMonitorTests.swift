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
