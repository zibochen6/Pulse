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
    guard let type = entry[kCFProxyTypeKey as String] as? String else { return .unavailable }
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
}

struct NetworkSnapshot: Equatable, Sendable {
  let route: NetworkRoute
  let samples: [NetworkReading]
  var date = Date()
  var exit: NetworkExit? { samples.first { $0.site == .edge }?.exit }
  var median: Int? {
    let values = samples.compactMap(\.milliseconds).sorted()
    guard values.count >= 3 else { return nil }
    let i = values.count / 2
    return values.count.isMultiple(of: 2) ? (values[i - 1] + values[i] + 1) / 2 : values[i]
  }
}

struct NetworkProbe: Sendable {
  typealias OnExit = @MainActor @Sendable (NetworkReading) -> Void
  static func measure(_ route: NetworkRoute, onExit: @escaping OnExit = { _ in }) async
    -> NetworkSnapshot
  {
    guard let proxy = route.curlProxy else { return NetworkSnapshot(route: route, samples: []) }
    let readings = await withTaskGroup(of: NetworkReading.self) { group in
      for site in NetworkSite.allCases {
        group.addTask { await request(site, proxy: proxy) }
      }
      var results = [NetworkSite: NetworkReading]()
      for await reading in group {
        results[reading.site] = reading
        if reading.exit != nil, !Task.isCancelled { await onExit(reading) }
      }
      return NetworkSite.allCases.compactMap { results[$0] }
    }
    return NetworkSnapshot(route: route, samples: readings)
  }

  static func arguments(_ site: NetworkSite, proxy: String) -> [String] {
    // Ignore .curlrc, proxy environment variables, bypass lists and redirects.
    var args = [
      "-q", "--silent", "--proxy", proxy, "--noproxy", "", "--proto", "=https",
      "--connect-timeout", "5", "--max-time", "7", "--write-out",
      "\n%{http_code} %{time_starttransfer}",
    ]
    if site == .edge {
      args += ["--max-filesize", "4096"]
    } else {
      args += ["--head", "--output", "/dev/null"]
    }
    return args + [site.endpoint]
  }

  private static func request(_ site: NetworkSite, proxy: String) async -> NetworkReading {
    let failure = NetworkReading(site: site)
    guard !Task.isCancelled else { return failure }
    let process = Process()
    let pipe = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    process.arguments = arguments(site, proxy: proxy)
    process.environment = ["LC_ALL": "C", "PATH": "/usr/bin:/bin"]
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    do {
      try process.run()
      // Output is bounded to a short trace plus two numeric fields. Never log the body.
      while process.isRunning {
        try await Task.sleep(for: .milliseconds(80))
      }
      try Task.checkCancellation()
      let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
      return parse(
        site, code: process.terminationStatus, output: String(decoding: output, as: UTF8.self))
    } catch {
      if process.isRunning { process.terminate() }
      return failure
    }
  }

  static func parse(_ site: NetworkSite, code: Int32, output: String) -> NetworkReading {
    let failure = NetworkReading(site: site, timedOut: code == 28)
    guard code == 0, let split = output.lastIndex(of: "\n") else { return failure }
    let fields = output[split...].split(whereSeparator: \.isWhitespace)
    guard fields.count == 2, let status = Int(fields[0]), site.accepts(status),
      let seconds = Double(fields[1]), seconds > 0, seconds <= 60
    else { return failure }
    let exit = site == .edge ? NetworkExit(trace: String(output[..<split])) : nil
    if site == .edge && exit == nil { return failure }
    return NetworkReading(
      site: site, milliseconds: max(1, Int((seconds * 1000).rounded())), exit: exit)
  }
}
