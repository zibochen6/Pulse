import CFNetwork
import Darwin
import Foundation

enum NetworkSite: String, CaseIterable, Sendable {
  case edge = "Cloudflare"
  case google = "Google"
  case video = "YouTube"
  case github = "GitHub"
  case chat = "ChatGPT"
  case gravity = "Antigravity"

  var endpoint: String {
    switch self {
    case .edge: "https://www.cloudflare.com/cdn-cgi/trace"
    case .google: "https://www.gstatic.com/generate_204"
    case .video: "https://www.youtube.com/generate_204"
    case .github: "https://github.com/robots.txt"
    case .chat: "https://chatgpt.com/robots.txt"
    case .gravity: "https://daily-cloudcode-pa.googleapis.com/"
    }
  }

  func accepts(_ status: Int) -> Bool {
    switch self {
    case .edge: status == 200
    case .google, .video: status == 204
    case .github, .chat: [200, 301, 302].contains(status)
    // The API root does not require sending credentials to test reachability.
    case .gravity: [200, 401, 403, 404, 405].contains(status)
    }
  }
}

enum NetworkRoute: Equatable, Sendable {
  case direct
  case proxy(socks: Bool, authority: String)
  case unavailable

  static func current() -> Self {
    guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() else {
      return .unavailable
    }
    let flags = settings as NSDictionary
    func enabled(_ key: String) -> Bool { (flags[key] as? NSNumber)?.boolValue == true }
    guard !enabled("ProxyAutoConfigEnable"), !enabled("ProxyAutoDiscoveryEnable") else {
      return .unavailable
    }
    let configured = ["HTTPEnable", "HTTPSEnable", "SOCKSEnable"].contains(where: enabled)
    // A single summary cannot identify different routes for different destinations.
    var selected: Self?
    for site in NetworkSite.allCases {
      guard let url = URL(string: site.endpoint),
        let entries = CFNetworkCopyProxiesForURL(url as CFURL, settings).takeRetainedValue()
          as? [[String: Any]], let first = entries.first
      else { return .unavailable }
      let route = resolve(first, configured: configured)
      if let selected, route != selected { return .unavailable }
      selected = route
    }
    return selected ?? .unavailable
  }

  static func resolve(_ entry: [String: Any], configured: Bool) -> Self {
    guard entry[kCFProxyUsernameKey as String] == nil, entry[kCFProxyPasswordKey as String] == nil,
      let type = entry[kCFProxyTypeKey as String] as? String
    else { return .unavailable }
    if type == kCFProxyTypeNone as String { return configured ? .unavailable : .direct }
    let socks = type == kCFProxyTypeSOCKS as String
    guard socks || type == kCFProxyTypeHTTPS as String || type == kCFProxyTypeHTTP as String,
      var host = entry[kCFProxyHostNameKey as String] as? String, !host.isEmpty,
      let port = (entry[kCFProxyPortNumberKey as String] as? NSNumber)?.intValue,
      (1...65535).contains(port)
    else { return .unavailable }
    if host.contains(":") {
      if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
      var address = in6_addr()
      guard inet_pton(AF_INET6, host, &address) == 1 else { return .unavailable }
      host = "[\(host)]"
    } else if !host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) })
    {
      return .unavailable
    }
    return .proxy(socks: socks, authority: "\(host):\(port)")
  }

  var curlProxy: String? {
    switch self {
    case .direct: ""
    case .proxy(let socks, let authority): (socks ? "socks5h://" : "http://") + authority
    case .unavailable: nil
    }
  }
}

struct NetworkExit: Equatable, Sendable {
  let region: String
  let address: String

  init?(trace: String) {
    func field(_ key: String) -> String? {
      let values = trace.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(key) }
      guard values.count == 1, let value = values.first else { return nil }
      return String(value.dropFirst(key.count))
    }
    guard let region = field("loc="), region.utf8.count == 2,
      region.utf8.allSatisfy({ (65...90).contains($0) }),
      let address = field("ip="), !address.utf8.contains(0)
    else { return nil }
    var v4 = in_addr()
    var v6 = in6_addr()
    guard inet_pton(AF_INET, address, &v4) == 1 || inet_pton(AF_INET6, address, &v6) == 1
    else { return nil }
    self.region = region
    self.address = address
  }
}

struct NetworkReading: Equatable, Sendable {
  let site: NetworkSite
  var milliseconds: Int?
  var exit: NetworkExit?
  var timedOut = false
  var sampledAt: Date?
}

struct NetworkSnapshot: Equatable, Sendable {
  let route: NetworkRoute
  var samples: [NetworkReading]
  var date = Date()
  var sharedLine: String?
  var sharedRegion: String?
  var tunnel: TunnelSummary?
  var tunnelSince: Date?
  var monitor: MonitorDetails?
  var region: String? { exit?.region ?? sharedRegion }
  var exit: NetworkExit? { samples.first { $0.site == .edge }?.exit }
  var median: Int? {
    let values = samples.compactMap(\.milliseconds).sorted()
    guard values.count >= 3 else { return nil }
    let i = values.count / 2
    return values.count.isMultiple(of: 2) ? (values[i - 1] + values[i] + 1) / 2 : values[i]
  }
}

// All mutations and reads run on one utility queue. The cancellation hook only
// sets an atomic flag and wakes the blocked multi handle. No child processes.
private final class NetworkBatch: @unchecked Sendable {
  let handle: OpaquePointer
  init?() {
    guard let handle = pn_create() else { return nil }
    self.handle = handle
  }
  deinit { pn_destroy(handle) }

  func readings(_ sites: [NetworkSite], proxy: String) -> AsyncStream<NetworkReading> {
    AsyncStream { stream in
      stream.onTermination = { [self] reason in
        if case .cancelled = reason { pn_cancel(handle) }
      }
      DispatchQueue.global(qos: .utility).async { [self] in
        defer { stream.finish() }
        for (index, site) in sites.enumerated() {
          if !pn_add(handle, Int32(index), site.endpoint, proxy, site == .edge) {
            stream.yield(NetworkReading(site: site))
          }
        }
        var result = PNResult()
        while pn_next(handle, &result) {
          let site = sites[Int(result.index)]
          let trace =
            site == .edge
            ? String(
              decoding: UnsafeRawBufferPointer(start: result.body, count: result.length),
              as: UTF8.self) : ""
          stream.yield(
            NetworkProbe.parse(
              site, code: result.code, status: result.status,
              seconds: result.seconds, trace: trace))
        }
      }
    }
  }
}

struct NetworkProbe: Sendable {
  typealias OnExit = @MainActor @Sendable (NetworkReading) -> Void

  static func measure(_ route: NetworkRoute, onExit: @escaping OnExit = { _ in }) async
    -> NetworkSnapshot
  {
    await run(route, sites: NetworkSite.allCases, onExit: onExit)
  }

  static func trace(_ route: NetworkRoute) async -> NetworkExit? {
    await run(route, sites: [.edge], onExit: { _ in }).exit
  }

  private static func run(
    _ route: NetworkRoute, sites: [NetworkSite],
    onExit: @escaping OnExit
  ) async -> NetworkSnapshot {
    guard !Task.isCancelled, let proxy = route.curlProxy, let batch = NetworkBatch() else {
      return NetworkSnapshot(route: route, samples: [])
    }
    var results = [NetworkSite: NetworkReading]()
    for await reading in batch.readings(sites, proxy: proxy) {
      results[reading.site] = reading
      if reading.exit != nil, !Task.isCancelled { await onExit(reading) }
    }
    return NetworkSnapshot(
      route: route, samples: sites.map { results[$0] ?? NetworkReading(site: $0) })
  }

  static func parse(
    _ site: NetworkSite, code: Int32, status: Int, seconds: Double,
    trace: String = ""
  ) -> NetworkReading {
    let failure = NetworkReading(site: site, timedOut: code == 28)
    guard code == 0, site.accepts(status), seconds > 0, seconds <= 60 else { return failure }
    let exit = site == .edge ? NetworkExit(trace: trace) : nil
    if site == .edge && exit == nil { return failure }
    return NetworkReading(
      site: site, milliseconds: max(1, Int((seconds * 1000).rounded())), exit: exit)
  }
}
