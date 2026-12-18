import CFNetwork
import Foundation
import XCTest

@testable import Pulse

final class NetworkStatusTests: XCTestCase {
  func testTunnelSummaryValidationAndPresentation() throws {
    func summary(_ name: String, ready: Int = 4) -> TunnelSummary {
      TunnelSummary(
        provider: "Fixture", node: name, state: "ok", device: "utun12",
        total: 9, ready: ready, switches: 1, pid: 2000)
    }
    XCTAssertFalse(summary("https://example.org").valid)
    XCTAssertFalse(summary("Line\nBad").valid)
    XCTAssertFalse(summary("Line", ready: 10).valid)
    let valid = summary("Tokyo 02")
    XCTAssertTrue(valid.valid)
    let snapshot = NetworkSnapshot(route: .direct, samples: [], tunnel: valid)
    let details = NetworkPresentation(snapshot: snapshot, locale: .current).details
    XCTAssertTrue(details.contains("Clash TUN   Fixture · Tokyo 02"))
    XCTAssertTrue(details.contains("4/9"))
  }

  func testPublicTraceRequiresUnambiguousAddressAndCountry() {
    XCTAssertEqual(NetworkExit(trace: "ip=203.0.113.42\nloc=SG\n")?.region, "SG")
    XCTAssertEqual(NetworkExit(trace: "loc=JP\r\nip=2001:db8::5\r\n")?.address, "2001:db8::5")
    for record in [
      "loc=SG", "ip=1.2.3.4\nloc=UK\nloc=JP", "ip=0.1.2.3\nip=4.5.6.7\nloc=DE",
      "ip=not an ip\nloc=JP", "loc=🇸🇬\nip=203.0.113.4", "ip=1.1.1.1\u{0}oops\nloc=SG",
    ] {
      XCTAssertNil(NetworkExit(trace: record))
    }
  }

  func testInvalidHTTPTimeoutAndMalformedTraceCannotEnterMedian() {
    let trace = "ip=203.0.113.42\nloc=SG\n"
    XCTAssertEqual(
      NetworkProbe.parse(.edge, code: 0, status: 200, seconds: 0.1239, trace: trace).milliseconds,
      124)
    XCTAssertNil(NetworkProbe.parse(.edge, code: 0, status: 200, seconds: 0.3).milliseconds)
    XCTAssertNil(NetworkProbe.parse(.chat, code: 56, status: 200, seconds: 0.9).milliseconds)
    XCTAssertNil(NetworkProbe.parse(.google, code: 0, status: 403, seconds: 0.8).milliseconds)
    XCTAssertTrue(NetworkProbe.parse(.video, code: 28, status: 0, seconds: 7).timedOut)
    XCTAssertNil(NetworkProbe.parse(.chat, code: 0, status: 200, seconds: .nan).milliseconds)
    XCTAssertEqual(
      NetworkProbe.parse(.gravity, code: 0, status: 404, seconds: 1.125).milliseconds, 1125)
  }

  func testMedianThresholdsAndAtLeastThreeSamples() {
    func snapshot(_ values: [Int?]) -> NetworkSnapshot {
      NetworkSnapshot(
        route: .direct,
        samples: zip(NetworkSite.allCases, values).map {
          NetworkReading(site: $0.0, milliseconds: $0.1)
        })
    }
    XCTAssertNil(snapshot([10, 20, nil, nil]).median)
    XCTAssertEqual(snapshot([nil, 30, 3000, 400, nil]).median, 400)
    XCTAssertEqual(snapshot([4238, 4263, 249, 1167, 1198, 366]).median, 1183)
    for (ms, expected) in [
      (499, NetworkPresentation.Quality.fast), (500, .average), (1500, .average), (1501, .slow),
    ] {
      let model = NetworkPresentation(snapshot: snapshot([1, ms, 3000]), locale: .current)
      XCTAssertEqual(model.quality, expected)
    }
  }

  func testProxyRoutingDoesNotAllowBypassOrCredentials() throws {
    let none = [kCFProxyTypeKey as String: kCFProxyTypeNone as String]
    XCTAssertEqual(NetworkRoute.resolve(none, configured: false), .direct)
    XCTAssertEqual(NetworkRoute.resolve(none, configured: true), .unavailable)
    func proxy(_ host: String, _ port: Int, _ type: CFString) -> NetworkRoute {
      NetworkRoute.resolve(
        [
          kCFProxyTypeKey as String: type as String,
          kCFProxyHostNameKey as String: host, kCFProxyPortNumberKey as String: port,
        ], configured: true)
    }
    let https = proxy("127.0.0.1", 7890, kCFProxyTypeHTTPS)
    let socks = proxy("::1", 7897, kCFProxyTypeSOCKS)
    XCTAssertEqual(https.curlProxy, "http://127.0.0.1:7890")
    XCTAssertEqual(socks.curlProxy, "socks5h://[::1]:7897")
    XCTAssertNil(proxy("credentials@host", 80, kCFProxyTypeHTTP).curlProxy)
    XCTAssertNil(proxy("localhost", 70000, kCFProxyTypeHTTP).curlProxy)
    XCTAssertNil(proxy("localhost", 7890, kCFProxyTypeAutoConfigurationURL).curlProxy)
    XCTAssertEqual(NetworkRoute.direct.curlProxy, "")
    XCTAssertNil(NetworkRoute.unavailable.curlProxy)
    XCTAssertTrue(NetworkSite.allCases.allSatisfy { $0.endpoint.hasPrefix("https://") })
  }

  func testAddressOnlyAppearsInDetailsAndIsDiscardedOnTraceFailure() {
    let edge = NetworkProbe.parse(
      .edge, code: 0, status: 200, seconds: 0.125, trace: "ip=2001:db8::9\nloc=SG\n")
    let samples = [
      edge, NetworkReading(site: .google, milliseconds: 600),
      NetworkReading(site: .chat, milliseconds: 200), NetworkReading(site: .github, timedOut: true),
    ]
    let model = NetworkPresentation(
      snapshot: NetworkSnapshot(route: .direct, samples: samples),
      locale: Locale(identifier: "zh-Hans"))
    XCTAssertEqual(model.flag, "🇸🇬")
    XCTAssertEqual(model.title, "新加坡")
    XCTAssertEqual(model.latency, "200 ms")
    XCTAssertTrue(model.details.contains("2001:db8::9"))
    XCTAssertTrue(model.details.contains("GitHub"))
    let failed = NetworkPresentation(
      snapshot: NetworkSnapshot(route: .direct, samples: Array(samples.dropFirst())),
      locale: .current)
    XCTAssertNil(failed.flag)
    XCTAssertNil(failed.latency)
    XCTAssertFalse(failed.details.contains("2001:db8::9"))
  }
}

private actor SampleQueue {
  var paths: [NetworkRoute] = []
  private var responses: [Int: CheckedContinuation<NetworkSnapshot, Never>] = [:]
  func measure(_ path: NetworkRoute) async -> NetworkSnapshot {
    let index = paths.count
    paths.append(path)
    return await withCheckedContinuation { responses[index] = $0 }
  }
  func complete(_ index: Int, ms: Int) {
    guard let next = responses.removeValue(forKey: index) else { return }
    next.resume(
      returning: NetworkSnapshot(
        route: paths[index], samples: [NetworkReading(site: .chat, milliseconds: ms)]))
  }
}

@MainActor
final class NetworkLifecycleTests: XCTestCase {
  private func waitUntil(_ predicate: () async -> Bool) async throws {
    for _ in 0..<150 {
      if await predicate() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Network state did not settle")
  }
  func testOpenCloseCacheClickAndExpiry() async throws {
    var now = Date()
    let queue = SampleQueue()
    let controller = NetworkStatusController(
      route: { .direct }, now: { now }, measure: { route, _ in await queue.measure(route) })
    controller.refresh()
    XCTAssertFalse(controller.isRefreshing)
    controller.setVisible(true)
    controller.refresh()
    try await waitUntil { await queue.paths.count == 1 }
    await queue.complete(0, ms: 150)
    try await waitUntil { !controller.isRefreshing }
    controller.setVisible(false)
    now.addTimeInterval(59)
    controller.setVisible(true)
    XCTAssertFalse(controller.isRefreshing)
    controller.setVisible(false)
    now.addTimeInterval(1)
    controller.setVisible(true)
    try await waitUntil { await queue.paths.count == 2 }
    await queue.complete(1, ms: 200)
    try await waitUntil { !controller.isRefreshing }
    controller.refresh()
    try await waitUntil { await queue.paths.count == 3 }
    await queue.complete(2, ms: 250)
    try await waitUntil { !controller.isRefreshing }
    XCTAssertEqual(controller.snapshot?.samples.first?.milliseconds, 250)
    controller.setVisible(false)
    controller.invalidate()
    XCTAssertNil(controller.snapshot)
    XCTAssertFalse(controller.isRefreshing)
  }

  func testOldResultsCannotReplaceNewProxyAfterQuickReopen() async throws {
    var path = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7890")
    let queue = SampleQueue()
    let controller = NetworkStatusController(
      route: { path }, measure: { route, _ in await queue.measure(route) })
    controller.setVisible(true)
    try await waitUntil { await queue.paths.count == 1 }
    controller.setVisible(false)
    path = .proxy(socks: false, authority: "127.0.0.1:7897")
    controller.setVisible(true)
    try await waitUntil { await queue.paths.count == 2 }
    await queue.complete(1, ms: 200)
    try await waitUntil { !controller.isRefreshing }
    await queue.complete(0, ms: 3000)
    try await Task.sleep(for: .milliseconds(50))
    XCTAssertEqual(controller.snapshot?.route, path)
    XCTAssertEqual(controller.snapshot?.samples.first?.milliseconds, 200)
    controller.invalidate()
    XCTAssertNil(controller.snapshot)
    try await waitUntil { await queue.paths.count == 3 }
    controller.setVisible(false)
    await queue.complete(2, ms: 500)
    XCTAssertNil(controller.snapshot)
  }

  func testEarlyExitChangesHideOldIPAndDoNotMixMeasurements() async throws {
    let queue = SampleQueue()
    let old = NetworkProbe.parse(
      .edge, code: 0, status: 200, seconds: 0.100, trace: "ip=203.0.113.42\nloc=SG\n")
    let new = NetworkProbe.parse(
      .edge, code: 0, status: 200, seconds: 0.125, trace: "ip=203.0.113.43\nloc=JP\n")
    let controller = NetworkStatusController(
      snapshot: NetworkSnapshot(
        route: .direct,
        samples: [
          old, NetworkReading(site: .chat, milliseconds: 100),
          NetworkReading(site: .github, milliseconds: 200),
        ]),
      route: { .direct },
      measure: { route, progress in
        await progress(new)
        return await queue.measure(route)
      })
    controller.setVisible(true)
    XCTAssertEqual(controller.snapshot?.median, 100)
    controller.refresh()
    try await waitUntil { await queue.paths.count == 1 }
    XCTAssertEqual(controller.snapshot?.exit?.region, "JP")
    XCTAssertNil(controller.snapshot?.median)
    XCTAssertTrue(controller.isRefreshing)
    let interim = NetworkPresentation(
      snapshot: controller.snapshot, locale: .current, refreshing: true)
    XCTAssertFalse(interim.details.contains("203.0.113.42"))
    XCTAssertTrue(interim.details.contains("203.0.113.43"))
    controller.setVisible(false)
    await queue.complete(0, ms: 500)
    XCTAssertNil(controller.snapshot)
  }

  func testUnknownRouteSendsNoRequests() async {
    let controller = NetworkStatusController(
      route: { .unavailable },
      measure: { _, _ in
        XCTFail("Unverified route was probed")
        return NetworkSnapshot(route: .direct, samples: [])
      })
    controller.setVisible(true)
    XCTAssertEqual(controller.snapshot?.route, .unavailable)
    XCTAssertFalse(controller.isRefreshing)
    controller.setVisible(false)
  }
}

private actor ProbeCounts {
  var shared = 0
  var addresses = 0
  var manual = 0
  func samples(_ route: NetworkRoute, at date: Date) -> NetworkSnapshot {
    shared += 1
    return NetworkSnapshot(
      route: route,
      samples: NetworkSite.allCases.map {
        NetworkReading(site: $0, milliseconds: 111)
      }, date: date, sharedLine: "fixture", sharedRegion: "SG")
  }
  func trace() -> NetworkExit? {
    addresses += 1
    return NetworkExit(trace: "ip=192.0.2.1\nloc=SG")
  }
  func measure(_ route: NetworkRoute) -> NetworkSnapshot {
    manual += 1
    return NetworkSnapshot(
      route: route,
      samples: NetworkSite.allCases.map {
        NetworkReading(site: $0, milliseconds: 222)
      })
  }
  var totals: [Int] { [shared, addresses, manual] }
}

extension NetworkLifecycleTests {
  func testOneHundredOpensReuseGuardAndOnlyRequestOneTrace() async throws {
    let counts = ProbeCounts()
    let route = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7890")
    let controller = NetworkStatusController(
      route: { route }, shared: { path, date, _, _ in await counts.samples(path, at: date) },
      trace: { _ in await counts.trace() }, conservePower: { false },
      measure: { path, _ in await counts.measure(path) })
    controller.setBackgroundEnabled(true)
    try await waitUntil { controller.snapshot?.median == 111 }
    XCTAssertEqual(controller.snapshot?.region, "SG")
    XCTAssertNil(controller.snapshot?.exit)
    for _ in 0..<100 {
      controller.setVisible(true)
      XCTAssertEqual(controller.snapshot?.median, 111)
      try await waitUntil { !controller.isRefreshing }
      XCTAssertEqual(controller.snapshot?.exit?.address, "192.0.2.1")
      controller.setVisible(false)
    }
    let automatic = await counts.totals
    XCTAssertEqual(automatic, [2, 1, 0])
    controller.setVisible(true)
    controller.refresh()
    controller.refresh()
    try await waitUntil { controller.snapshot?.median == 222 }
    let clicked = await counts.totals
    XCTAssertEqual(clicked, [2, 1, 1])
    controller.setSleeping(true)
    XCTAssertNil(controller.snapshot)
    controller.refresh()
    XCTAssertFalse(controller.isRefreshing)
    controller.setVisible(false)
    controller.setSleeping(false)
    try await waitUntil { controller.snapshot?.median == 111 }
    controller.setBackgroundEnabled(false)
    let restored = await counts.totals
    XCTAssertEqual(restored, [3, 1, 1])
  }

  func testEnergyAndFailureCadence() {
    XCTAssertEqual(
      [0, 1, 2, 3, 4].map { NetworkStatusController.interval(idle: false, failures: $0) },
      [60, 120, 240, 300, 300])
    XCTAssertEqual(NetworkStatusController.interval(idle: true, failures: 0), 300)
  }

  func testSharedSamplesExcludeOldRouteErrorsAndStaleData() throws {
    typealias Status = SharedNetworkStatus.Status
    let now = Date(timeIntervalSince1970: 1_000)
    let path = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7890")
    let readings: [String: Status.Reading] = [
      "Cloudflare": .init(
        at: 995, sample: .init(target: "Cloudflare", error: 0, code: 204, first: 150)),
      "Google": .init(at: 960, sample: .init(target: "Google", error: 0, code: 204, first: 200)),
      "YouTube": .init(at: 990, sample: .init(target: "YouTube", error: 28, code: 204, first: 999)),
      "GitHub": .init(at: 950, sample: .init(target: "GitHub", error: 0, code: 200, first: 650)),
      "ChatGPT": .init(at: 880, sample: .init(target: "ChatGPT", error: 0, code: 200, first: 700)),
      "Antigravity": .init(
        at: 986, sample: .init(target: "Google", error: 0, code: 204, first: 888)),
    ]
    func sample(
      _ session: String = "监测中", idle: Bool = false, timestamp: Double = 996,
      since: Date? = nil, change: Double = 700, pause: Double = 0
    ) -> NetworkSnapshot? {
      let status = Status(
        timestamp: timestamp, session: session, global: true, label: "line",
        region: "SG", lastChange: change, pauseUntil: pause, readings: readings)
      return SharedNetworkStatus.snapshot(status, route: path, now: now, idle: idle, since: since)
    }
    let live = try XCTUnwrap(sample())
    XCTAssertEqual(live.median, 200)
    XCTAssertEqual(live.samples.compactMap(\.milliseconds), [150, 200, 650])
    XCTAssertTrue(live.samples[2].timedOut)
    XCTAssertEqual(sample(idle: true)?.median, 425)
    XCTAssertNil(sample("暂停"))
    XCTAssertNil(sample(timestamp: 900))
    XCTAssertNil(sample(change: 989))
    XCTAssertNil(sample(since: now))
    XCTAssertNil(sample(pause: 1100))
    let details = NetworkPresentation(snapshot: live, locale: .current, refreshing: true).details
    XCTAssertTrue(details.contains("GitHub"))
    XCTAssertTrue(details.contains("650 ms"))
  }
}

extension NetworkStatusTests {
  func testIndependentFailureConfirmationAndRecovery() {
    func sample(_ failures: Set<NetworkSite>, region: String = "SG") -> NetworkSnapshot {
      let samples = NetworkSite.allCases.map {
        NetworkReading(site: $0, milliseconds: failures.contains($0) ? nil : 250)
      }
      return NetworkSnapshot(route: .direct, samples: samples, sharedRegion: region)
    }
    var health = RouteHealth()
    for _ in 0..<5 { health.observe(sample([.google, .video, .gravity])) }
    XCTAssertFalse(health.confirmed)
    health.observe(sample([.chat, .github]))
    XCTAssertTrue(health.recheck)
    health.observe(sample([.chat, .github]))
    XCTAssertTrue(health.confirmed)
    health.observe(sample([]))
    XCTAssertFalse(health.confirmed)
    for _ in 0..<2 { health.observe(sample([.chat])) }
    XCTAssertFalse(health.confirmed)
    health.observe(sample([.chat]))
    XCTAssertTrue(health.confirmed)
    for _ in 0..<2 { health.observe(sample([], region: "HK")) }
    XCTAssertEqual(health.excluded, 2)
    XCTAssertTrue(health.confirmed)
  }

  func testStabilityAndManualHold() {
    var stable = NodeStats()
    var unstable = NodeStats()
    for i in 1...8 {
      stable.add(200, now: i)
      unstable.add(i == 3 ? 0 : (i == 8 ? 1500 : 50), now: i)
    }
    XCTAssertLessThan(stable.score, unstable.score)
    XCTAssertTrue(stable.reliable(at: 9))
    XCTAssertFalse(stable.reliable(at: 1810))
    stable.add(0, now: 9)
    stable.add(0, now: 10)
    XCTAssertEqual(stable.hold, 1810)
    XCTAssertEqual(RouteMonitor.protection(previous: "A", available: ["A", "B"], now: 100), 1000)
    XCTAssertEqual(RouteMonitor.protection(previous: "A", available: ["B"], now: 100), 0)
  }

  func testManagedSubscriptionsAndRenaming() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    try FileManager.default.createDirectory(
      at: folder.appendingPathComponent("profiles"), withIntermediateDirectories: true)
    func write(_ file: String, _ data: String) throws {
      try data.write(to: folder.appendingPathComponent(file), atomically: true, encoding: .utf8)
    }
    let patch =
      #"{"proxy-providers":{"overseas":{"type":"inline","payload":[]}},"proxy-groups":[{"name":"海外低延迟","interrupt-exist-connections":false}]}"#
    try write("profiles/Script.js", ManagedPool.prefix + patch + ManagedPool.suffix)
    try write(
      "profiles.yaml",
      """
      items:
        - {uid: spent, type: remote, file: spent.yaml, extra: {total: 10, upload: 3, download: 7}}
        - {uid: old, type: remote, file: old.yaml, extra: {expire: 99}}
        - {uid: good, type: remote, file: active.yaml, extra: {expire: 200}}
      """)
    try write(
      "profiles/active.yaml",
      """
      proxies:
        - {name: 日本 01, type: ss, server: example.org, port: 1234}
        - {name: 日本转香港, type: ss, server: example.org, port: 1235}
        - {name: 美国 TW01, type: ss, server: example.org, port: 1236}
      """)
    let pool = try ManagedPool(root: folder, now: 100)
    XCTAssertEqual(pool.keys.count, 1)
    XCTAssertFalse(pool.unchanged(200))
    try write(
      "profiles/active.yaml", "proxies: [{name: JP02, type: ss, server: example.org, port: 1234}]")
    let renamed = try ManagedPool(root: folder, now: 101)
    XCTAssertEqual(pool.keys.values.first, renamed.keys.values.first)
    XCTAssertTrue(try ManagedPool(root: folder, now: 201).keys.isEmpty)
    try write("profiles/Script.js", "custom")
    XCTAssertThrowsError(try ManagedPool(root: folder, now: 201))
  }

  func testHistoryExpiryAndTunnelExclusions() {
    var history = RouteHistory()
    history.add(
      "abcde",
      samples: [NetworkReading(site: .chat, milliseconds: 150), NetworkReading(site: .github)],
      at: 1)
    XCTAssertTrue(history.rows.first?.contains("50%") == true)
    history.add("fghij", samples: [], at: 604802)
    XCTAssertNil(history.entries["abcde"])
    var tun: ProxyMap = ["device": "utun1", "route-exclude-address": ["127.0.0.0/8"]]
    ManagedPool.protect(&tun)
    ManagedPool.protect(&tun)
    XCTAssertEqual(tun["device"] as? String, "utun1")
    XCTAssertEqual(
      tun["route-exclude-address"] as? [String], ["127.0.0.0/8"] + ManagedPool.exclusions)
  }
}
