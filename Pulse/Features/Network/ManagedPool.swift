import Foundation
import Yams

typealias ProxyMap = [String: Any]

/// Only the explicit V2 inline selector is managed. Never evaluate JavaScript,
/// fetch subscription URLs, or overwrite an unrelated Verge script.
struct ManagedPool {
  static let group = "海外低延迟"
  static let empty = "无可用海外订阅"
  static let prefix = "var OVERSEAS_V2 = "
  static let suffix =
    ";\nfunction main(config, profileName) { for (var key in OVERSEAS_V2) config[key]=OVERSEAS_V2[key]; return config; }\n"
  static let exclusions = [
    "100.64.0.0/10", "fd7a:115c:a1e0::/48", "192.168.0.0/16", "169.254.0.0/16", "10.42.0.0/24",
  ]
  static let root = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
  enum Failure: Error { case unsafe, invalid }
  var keys: [String: String] = [:], providers: [String: String] = [:]
  var files: [URL: Date] = [:]
  var expires = Int.max
  var original = "", script = ""
  var patch: ProxyMap = [:]
  var oldKeys: [String: String] = [:]
  let scriptURL: URL
  let rootURL: URL

  static func allowed(_ name: String) -> Bool {
    guard (1...160).contains(name.count), name.rangeOfCharacter(from: .controlCharacters) == nil,
      name.range(
        of:
          #"香港|台湾|台灣|臺灣|澳门|澳門|中国|中國|大陆|大陸|台北|臺北|🇨🇳|🇹🇼|🇭🇰|🇲🇴|HK|TW|Macau|Macao|Taiwan|Hong.?Kong|China|TPE|\b(?:MO|CN)\d*\b|下载|过期|到期|剩余|重置|流量|http|://"#,
        options: [.regularExpression, .caseInsensitive]) == nil
    else { return false }
    return name.range(
      of:
        #"日本|新加坡|美国|韩国|英国|德国|法国|加拿大|澳大利亚|马来西亚|荷兰|🇯🇵|🇸🇬|🇺🇸|🇰🇷|🇬🇧|🇩🇪|🇫🇷|🇨🇦|🇦🇺|🇲🇾|🇳🇱|\b(?:JP|SG|US|KR|GB|DE|FR|CA|AU|MY|NL)(?=\d|\b)"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

  static func eligible(_ extra: ProxyMap, now: Int) -> Bool {
    func number(_ k: String) -> Double { Double(String(describing: extra[k] ?? 0)) ?? 0 }
    let total = number("total")
    let expiry = number("expire")
    return (total <= 0 || number("upload") + number("download") < total)
      && (expiry <= 0 || expiry > Double(now))
  }

  static func yaml(_ url: URL) throws -> ProxyMap {
    guard let map = try Yams.load(yaml: read(url)) as? ProxyMap else { throw Failure.invalid }
    return map
  }

  static func read(_ url: URL) throws -> String {
    let attr = try url.resourceValues(forKeys: [
      .isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey,
    ])
    guard attr.isRegularFile == true, attr.isSymbolicLink == false,
      (attr.fileSize ?? Int.max) < 4_000_000
    else { throw Failure.unsafe }
    return try String(contentsOf: url, encoding: .utf8)
  }

  static func identity(_ node: ProxyMap) throws -> String {
    let bytes = try JSONSerialization.data(
      withJSONObject: node.filter { $0.key != "name" }, options: [.sortedKeys])
    return routeDigest(String(decoding: bytes, as: UTF8.self))
  }

  func unchanged(_ now: Int) -> Bool {
    now < expires
      && files.allSatisfy { url, stamp in
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
          == stamp
      }
  }

  init(root: URL = Self.root, now: Int) throws {
    rootURL = root
    scriptURL = root.appendingPathComponent("profiles/Script.js")
    let db = root.appendingPathComponent("profiles.yaml")
    func stamp(_ url: URL) throws -> Date {
      guard
        let date = try url.resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate
      else { throw Failure.invalid }
      return date
    }
    files = [scriptURL: try stamp(scriptURL), db: try stamp(db)]
    original = try Self.read(scriptURL)
    guard original.hasPrefix(Self.prefix), original.hasSuffix(Self.suffix),
      let parsed = try JSONSerialization.jsonObject(
        with: Data(original.dropFirst(Self.prefix.count).dropLast(Self.suffix.count).utf8))
        as? ProxyMap,
      var sources = parsed["proxy-providers"] as? ProxyMap,
      var source = sources["overseas"] as? ProxyMap,
      source["type"] as? String == "inline", let previous = source["payload"] as? [ProxyMap],
      let groups = parsed["proxy-groups"] as? [ProxyMap],
      groups.first?["name"] as? String == Self.group,
      groups.first?["interrupt-exist-connections"] as? Bool == false,
      let items = try Self.yaml(db)["items"] as? [ProxyMap]
    else { throw Failure.unsafe }
    patch = parsed
    for node in previous {
      if let name = node["name"] as? String { oldKeys[name] = try Self.identity(node) }
    }
    var nodes = [ProxyMap]()
    for item in items where item["type"] as? String == "remote" {
      guard let uid = item["uid"] as? String, let file = item["file"] as? String,
        uid.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil,
        file.range(of: #"^[A-Za-z0-9_.-]+\.ya?ml$"#, options: .regularExpression) != nil
      else { throw Failure.invalid }
      let extra = item["extra"] as? ProxyMap ?? [:]
      guard Self.eligible(extra, now: now) else { continue }
      if let expiry = extra["expire"] as? Int, expiry > now { expires = min(expires, expiry) }
      let url = root.appendingPathComponent("profiles/" + file)
      files[url] = try stamp(url)
      guard let list = try Self.yaml(url)["proxies"] as? [ProxyMap] else { throw Failure.invalid }
      for (index, var node) in list.enumerated() {
        guard let name = node["name"] as? String, Self.allowed(name),
          let type = node["type"] as? String,
          ["ss", "vmess", "vless", "trojan", "hysteria2", "tuic", "anytls", "ssr"].contains(type),
          node["dialer-proxy"] == nil, node["server"] is String, node["port"] != nil
        else { continue }
        let label = "OS-\(uid)-\(index) " + name.replacingOccurrences(of: ",", with: " ")
        node["name"] = label
        keys[label] = try Self.identity(node)
        providers[label] = item["name"] as? String ?? "Clash"
        nodes.append(node)
      }
    }
    // Keep the previous order when possible to avoid a needless selector reset.
    let order = Dictionary(
      previous.enumerated().compactMap { i, node in
        (node["name"] as? String).map { ($0, i) }
      }, uniquingKeysWith: min)
    nodes.sort {
      (order[$0["name"] as? String ?? ""] ?? Int.max)
        < (order[$1["name"] as? String ?? ""] ?? Int.max)
    }
    if nodes.isEmpty { nodes = [["name": Self.empty, "type": "reject"]] }
    source["payload"] = nodes
    sources["overseas"] = source
    patch["proxy-providers"] = sources
    let bytes = try JSONSerialization.data(
      withJSONObject: patch, options: [.sortedKeys, .withoutEscapingSlashes])
    script =
      (previous as NSArray).isEqual(to: nodes)
      ? original : Self.prefix + String(decoding: bytes, as: UTF8.self) + Self.suffix
    guard unchanged(now) else { throw Failure.invalid }
  }

  static func protect(_ tun: inout ProxyMap) {
    var routes = tun["route-exclude-address"] as? [String] ?? []
    for route in exclusions where !routes.contains(route) { routes.append(route) }
    tun["route-exclude-address"] = routes
  }

  func runtime() throws -> String {
    var config = try Self.yaml(rootURL.appendingPathComponent("clash-verge.yaml"))
    guard config["mode"] as? String == "rule", config["mixed-port"] as? Int == 7897,
      var tun = config["tun"] as? ProxyMap, tun["enable"] as? Bool == true,
      let providers = config["proxy-providers"] as? ProxyMap,
      (providers["overseas"] as? ProxyMap)?["type"] as? String == "inline"
    else { throw Failure.unsafe }
    Self.protect(&tun)
    config["tun"] = tun
    config.merge(patch) { _, new in new }
    return String(decoding: try JSONSerialization.data(withJSONObject: config), as: UTF8.self)
  }
}
