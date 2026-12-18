import AppKit
import Foundation

/// Bound to the current user's local socket. No TCP fallback or secret in URLs.
struct ClashController: Sendable {
  static let bundle = "io.github.clash-verge-rev.clash-verge-rev"
  static let path = "/var/run/clash-verge-service/users/\(geteuid())/verge-mihomo.sock"
  static let mixed = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7897")
  static let selector = "/proxies/" + escape(ManagedPool.group)
  static func escape(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
  }
  static func request(_ path: String, method: String = "GET", body: ProxyMap? = nil) -> ProxyMap? {
    var info = stat()
    guard !Task.isCancelled, lstat(Self.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFSOCK,
      info.st_uid == geteuid() || info.st_uid == 0
    else { return nil }
    var payload = ""
    if let body {
      guard let data = try? JSONSerialization.data(withJSONObject: body) else { return nil }
      payload = String(decoding: data, as: UTF8.self)
    }
    var buffer = Data(count: path == "/connections" ? 2_000_000 : 262144)
    var length = 0
    let status = buffer.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
      pn_local_request(
        Self.path, path, method, payload, bytes.baseAddress?.assumingMemoryBound(to: CChar.self),
        bytes.count, &length)
    }
    guard (200..<300).contains(status) else { return nil }
    if length == 0 { return [:] }
    return (try? JSONSerialization.jsonObject(with: buffer.prefix(length))) as? ProxyMap
  }

  struct Group {
    var name: String, all: [String], device: String
    var tun: ProxyMap
  }

  static func active() -> Group? {
    guard !Task.isCancelled, NetworkRoute.current() == .direct,
      !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty,
      let config = request("/configs"), config["mode"] as? String == "rule",
      config["mixed-port"] as? Int == 7897, let tun = config["tun"] as? ProxyMap,
      tun["enable"] as? Bool == true, let device = tun["device"] as? String,
      device.hasPrefix("utun"), if_nametoindex(device) != 0,
      let group = request(selector), group["type"] as? String == "Selector",
      let now = group["now"] as? String, let all = group["all"] as? [String],
      all.contains(now), all.allSatisfy({ $0.hasPrefix("OS-") || $0 == ManagedPool.empty })
    else { return nil }
    return Group(name: now, all: all, device: device, tun: tun)
  }

  static func choose(from: String, to: String) -> Bool {
    guard let group = active(), group.name == from, group.all.contains(to),
      request(selector, method: "PUT", body: ["name": to]) != nil
    else { return false }
    return active()?.name == to
  }

  static func sync(_ pool: ManagedPool, group: Group) throws -> Group {
    let names = pool.keys.isEmpty ? Set([ManagedPool.empty]) : Set(pool.keys.keys)
    if pool.script == pool.original && names == Set(group.all) {
      var tun = group.tun
      ManagedPool.protect(&tun)
      if tun["auto-route"] as? Bool == true,
        (tun["route-exclude-address"] as? [String])
          != (group.tun["route-exclude-address"] as? [String]),
        active()?.name == group.name
      {
        guard request("/configs", method: "PATCH", body: ["tun": tun]) != nil else {
          throw ManagedPool.Failure.invalid
        }
      }
      return group
    }
    let runtime = try pool.runtime()
    guard pool.unchanged(Int(Date().timeIntervalSince1970)), active()?.name == group.name,
      try ManagedPool.read(pool.scriptURL) == pool.original
    else { throw ManagedPool.Failure.unsafe }
    // The core validates the complete configuration before applying it. Only
    // persist the script after success and if the user has not edited it.
    guard request("/configs?force=false", method: "PUT", body: ["payload": runtime]) != nil,
      var next = active(), Set(next.all) == names
    else { throw ManagedPool.Failure.invalid }
    let preferred =
      pool.keys.first { $0.value == pool.oldKeys[group.name] }?.key
      ?? (names.contains(group.name) ? group.name : nil)
    if let preferred, next.name != preferred, choose(from: next.name, to: preferred) {
      next.name = preferred
    }
    if pool.script != pool.original {
      guard active()?.name == next.name, try ManagedPool.read(pool.scriptURL) == pool.original
      else { throw ManagedPool.Failure.unsafe }
      let temp = pool.scriptURL.deletingLastPathComponent().appendingPathComponent(
        UUID().uuidString)
      guard
        FileManager.default.createFile(
          atPath: temp.path, contents: Data(pool.script.utf8),
          attributes: [.posixPermissions: 0o600])
      else { throw ManagedPool.Failure.invalid }
      defer { try? FileManager.default.removeItem(at: temp) }
      guard rename(temp.path, pool.scriptURL.path) == 0 else { throw ManagedPool.Failure.invalid }
    }
    return next
  }

  static func busy() -> Bool {
    guard let rows = request("/connections")?["connections"] as? [ProxyMap] else { return true }
    return rows.contains { row in
      guard let host = (row["metadata"] as? ProxyMap)?["host"] as? String else { return false }
      return ["chatgpt.com", "openai.com", "googleapis.com", "googlevideo.com"].contains {
        host == $0 || host.hasSuffix("." + $0)
      }
    }
  }

  static func delay(_ name: String, _ site: NetworkSite) -> Int {
    let expected = site == .chat ? 200 : 204
    let path =
      "/providers/proxies/overseas/" + escape(name) + "/healthcheck?url=" + escape(site.endpoint)
      + "&expected=\(expected)&timeout=4500"
    return request(path)?["delay"] as? Int ?? 0
  }
}
