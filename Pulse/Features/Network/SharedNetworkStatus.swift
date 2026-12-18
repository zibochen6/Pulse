import AppKit
import Darwin
import Foundation

struct TunnelSummary: Decodable, Equatable, Sendable {
  let provider, node, state, device: String
  let total, ready, switches: Int
  let pid: Int32

  var valid: Bool {
    pid > 1 && device.hasPrefix("utun") && (5...12).contains(device.count)
      && device.dropFirst(4).allSatisfy { $0.isASCII && $0.isNumber }
      && (0...10000).contains(total) && (0...total).contains(ready)
      && (0...10000).contains(switches) && ["ok", "checking", "failed", "empty"].contains(state)
      && [provider, node].allSatisfy { value in
        (1...80).contains(value.count) && !value.contains("://")
          && value.rangeOfCharacter(from: .controlCharacters) == nil
      }
  }
}

/// Optional read-only input. Neither subscriptions nor proxy settings are opened here.
enum SharedNetworkStatus {
  struct Audit: Decodable {
    let owner: String
    let global, listener, networkReady: Bool
  }
  struct Menu: Decodable { let process: Int32 }
  struct Status: Decodable {
    struct Reading: Decodable {
      struct Sample: Decodable {
        let target: String
        let error, code, first: Int
      }
      let at: TimeInterval
      let sample: Sample
    }
    let timestamp: TimeInterval
    let session: String
    let global: Bool
    let label: String
    let region: String?
    let lastChange: TimeInterval?
    let pauseUntil: TimeInterval?
    let readings: [String: Reading]
  }

  static func load(_ route: NetworkRoute, now: Date, idle: Bool, since: Date?) async
    -> NetworkSnapshot?
  {
    let tunnel = route == .direct
    guard tunnel || route == .proxy(socks: false, authority: "127.0.0.1:7890") else { return nil }
    let folder = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(
        tunnel ? ".local/share/verge-overseas/v2" : "Library/Application Support/LongmaoGuard",
        isDirectory: true)
    let directory = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard directory >= 0 else { return nil }
    defer { close(directory) }
    var info = stat()
    guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
    else { return nil }
    func read<T: Decodable>(_ name: String, _ type: T.Type) -> T? {
      let fd = openat(directory, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { return nil }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      defer { try? file.close() }
      var attr = stat()
      guard fstat(fd, &attr) == 0, attr.st_mode & S_IFMT == S_IFREG, attr.st_uid == geteuid(),
        attr.st_mode & 0o077 == 0, (1...32768).contains(attr.st_size),
        (-2...125).contains(now.timeIntervalSince1970 - Double(attr.st_mtimespec.tv_sec)),
        let data = try? file.read(upToCount: 32768), data.count == attr.st_size
      else { return nil }
      return try? JSONDecoder().decode(type, from: data)
    }
    if tunnel {
      struct Monitor: Decodable {
        let summary: TunnelSummary
        let status: Status
        init(from decoder: Decoder) throws {
          summary = try TunnelSummary(from: decoder)
          status = try Status(from: decoder)
        }
      }
      guard let monitor = read("status.json", Monitor.self), monitor.summary.valid,
        kill(monitor.summary.pid, 0) == 0, if_nametoindex(monitor.summary.device) != 0,
        !NSRunningApplication.runningApplications(
          withBundleIdentifier: "io.github.clash-verge-rev.clash-verge-rev"
        ).isEmpty,
        var result = snapshot(monitor.status, route: route, now: now, idle: idle, since: since)
      else { return nil }
      result.tunnel = monitor.summary
      if let since = monitor.status.lastChange, since > 0, since <= monitor.status.timestamp {
        result.tunnelSince = Date(timeIntervalSince1970: since)
      }
      return result
    }
    guard let audit = read("audit.json", Audit.self), audit.owner == "龙猫云",
      audit.listener, audit.networkReady, audit.global,
      let menu = read("menu.json", Menu.self), menu.process > 1,
      NSRunningApplication(processIdentifier: menu.process)?.bundleIdentifier
        == "com.chenzibo.longmao-guard",
      !NSRunningApplication.runningApplications(withBundleIdentifier: "com.lmspeed.clients.apex")
        .isEmpty,
      NSRunningApplication.runningApplications(
        withBundleIdentifier: "io.github.clash-verge-rev.clash-verge-rev"
      ).isEmpty,
      let status = read("status.json", Status.self)
    else { return nil }
    return snapshot(status, route: route, now: now, idle: idle, since: since)
  }

  static func snapshot(_ status: Status, route: NetworkRoute, now: Date, idle: Bool, since: Date?)
    -> NetworkSnapshot?
  {
    let time = now.timeIntervalSince1970
    guard status.session == "监测中", status.global, !status.label.isEmpty,
      (status.pauseUntil ?? 0) <= time, (-2...75).contains(time - status.timestamp)
    else { return nil }
    let start = max(since?.timeIntervalSince1970 ?? 0, status.lastChange ?? 0)
    let freshness: TimeInterval = idle ? 300 : 90
    var latest: TimeInterval = 0
    var count = 0
    let samples = NetworkSite.allCases.map { site -> NetworkReading in
      guard let reading = status.readings[site.rawValue],
        reading.sample.target == site.rawValue, reading.at >= start,
        reading.at <= status.timestamp + 2, (-2...freshness).contains(time - reading.at)
      else { return NetworkReading(site: site) }
      latest = max(latest, reading.at)
      count += 1
      let value = reading.sample
      // The guard uses a 204 endpoint for Cloudflare between trace requests.
      let accepted = site.accepts(value.code) || (site == .edge && value.code == 204)
      let valid = accepted && value.error == 0 && (1...60_000).contains(value.first)
      return NetworkReading(
        site: site, milliseconds: valid ? value.first : nil,
        timedOut: value.error == 28, sampledAt: Date(timeIntervalSince1970: reading.at))
    }
    guard count >= 3 else { return nil }
    let region = status.region.flatMap {
      $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) } ? $0 : nil
    }
    return NetworkSnapshot(
      route: route, samples: samples, date: Date(timeIntervalSince1970: latest),
      sharedLine: status.label, sharedRegion: region)
  }
}
