import CFNetwork
import Foundation
import XCTest

@testable import Pulse

final class NetworkStatusTests: XCTestCase {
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
    let trace = "ip=203.0.113.42\nloc=SG\n\n200 0.1239"
    XCTAssertEqual(NetworkProbe.parse(.edge, code: 0, output: trace).milliseconds, 124)
    XCTAssertNil(NetworkProbe.parse(.edge, code: 0, output: "\n200 0.3").milliseconds)
    XCTAssertNil(NetworkProbe.parse(.chat, code: 56, output: "\n200 0.9").milliseconds)
    XCTAssertNil(NetworkProbe.parse(.google, code: 0, output: "\n403 0.8").milliseconds)
    XCTAssertTrue(NetworkProbe.parse(.video, code: 28, output: "\n000 7").timedOut)
    XCTAssertNil(NetworkProbe.parse(.chat, code: 0, output: "\n200 NaN").milliseconds)
    XCTAssertEqual(NetworkProbe.parse(.gravity, code: 0, output: "\n404 1.125").milliseconds, 1125)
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
    for site in NetworkSite.allCases {
      let args = NetworkProbe.arguments(site, proxy: try XCTUnwrap(https.curlProxy))
      XCTAssertEqual(args.first, "-q")
      XCTAssertEqual(
        args[try XCTUnwrap(args.firstIndex(of: "--proxy")) + 1], "http://127.0.0.1:7890")
      XCTAssertEqual(args[try XCTUnwrap(args.firstIndex(of: "--noproxy")) + 1], "")
      XCTAssertEqual(args.last, site.endpoint)
      XCTAssertFalse(args.contains("--location"))
    }
  }

  func testAddressOnlyAppearsInDetailsAndIsDiscardedOnTraceFailure() {
    let edge = NetworkProbe.parse(.edge, code: 0, output: "ip=2001:db8::9\nloc=SG\n\n200 0.125")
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
    now.addTimeInterval(29)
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
    let old = NetworkProbe.parse(.edge, code: 0, output: "ip=203.0.113.42\nloc=SG\n\n200 0.100")
    let new = NetworkProbe.parse(.edge, code: 0, output: "ip=203.0.113.43\nloc=JP\n\n200 0.125")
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
