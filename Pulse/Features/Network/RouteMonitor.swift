import AppKit
import Foundation

struct MonitorDetails: Sendable, Equatable {
  var mode: String
  var message: String
  var line: String
  var history: [String]
  var recheck: Bool
  var alert: Bool
}

struct RouteTarget: Sendable {
  var path: NetworkRoute
  var line: String = ""
  var node: String?
  var syncError = false
  var probe: NetworkRoute { node == nil ? path : ClashController.mixed }
}

actor RouteMonitor {
  static let longmao = "com.lmspeed.clients.apex"
  static let localProxy = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7890")
  private var pool: ManagedPool?
  private var health = RouteHealth()
  private var lastLine = "", lastRound = 0
  private var history: RouteHistory?
  private var nodes: [String: NodeStats] = [:]
  private var since = 0, manualUntil = 0, lastSwitch = 0, switches = 0
  private var lastSelected = ""
  private var lastRotation = 0
  private var restored = false

  struct Saved: Codable {
    var nodes: [String: NodeStats]
    var selected: String
    var since, manual, lastSwitch, switches: Int
  }

  private func save(_ pool: ManagedPool) {
    let ids = Set(pool.keys.values)
    nodes = nodes.filter { ids.contains($0.key) }
    let state = Saved(
      nodes: nodes, selected: lastSelected, since: since, manual: manualUntil,
      lastSwitch: lastSwitch, switches: switches)
    if let data = try? JSONEncoder().encode(state) {
      UserDefaults.standard.set(data, forKey: "routeSelectorV1")
    }
  }

  private func restore(_ pool: ManagedPool) {
    guard !restored else { return }
    restored = true
    if let data = UserDefaults.standard.data(forKey: "routeSelectorV1"),
      let state = try? JSONDecoder().decode(Saved.self, from: data)
    {
      nodes = state.nodes
      lastSelected = state.selected
      since = state.since
      manualUntil = state.manual
      lastSwitch = state.lastSwitch
      switches = state.switches
      return
    }
    struct Legacy: Decodable {
      struct Stat: Decodable { let V: [Int], Last, Hold: Int }
      let History: [String: Stat], Last: String, Since, Manual, LastSwitch, Switches: Int
    }
    let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".local/share/verge-overseas/v2")
    guard let raw = try? ManagedPool.read(folder.appendingPathComponent("memory.json")),
      let legacy = try? JSONDecoder().decode(Legacy.self, from: Data(raw.utf8)),
      let mapping = try? ManagedPool.read(folder.appendingPathComponent("manifest.json")),
      let manifest = try? JSONSerialization.jsonObject(with: Data(mapping.utf8)) as? ProxyMap,
      let names = manifest["nodes"] as? [String: String]
    else { return }
    for (name, key) in pool.keys {
      if let old = names[name], let stat = legacy.History[old] {
        nodes[key] = NodeStats(values: Array(stat.V.suffix(8)), last: stat.Last, hold: stat.Hold)
      }
    }
    lastSelected = pool.keys[legacy.Last] ?? ""
    since = legacy.Since
    manualUntil = legacy.Manual
    lastSwitch = legacy.LastSwitch
    switches = legacy.Switches
  }
  private var now: Int { Int(Date().timeIntervalSince1970) }

  static func preferences() -> ProxyMap? {
    guard
      let raw = CFPreferencesCopyAppValue("flutter.config" as CFString, longmao as CFString)
        as? String
    else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? ProxyMap
  }

  static func longmaoLine() -> String? {
    guard !NSRunningApplication.runningApplications(withBundleIdentifier: longmao).isEmpty,
      let config = preferences(), let current = config["currentProfileId"] as? String,
      let profiles = config["profiles"] as? [ProxyMap],
      let profile = profiles.first(where: { $0["id"] as? String == current }),
      let selection = profile["lastNodeSelection"] as? String, !selection.isEmpty
    else { return nil }
    return routeDigest(selection)
  }

  static func protection(previous: String, available: Set<String>, now: Int) -> Int {
    !previous.isEmpty && available.contains(previous) ? now + 900 : 0
  }

  func prepare(_ path: NetworkRoute) -> RouteTarget {
    if path == Self.localProxy, let id = Self.longmaoLine() {
      pool = nil
      return RouteTarget(path: path, line: id)
    }
    guard path == .direct, let active = ClashController.active() else {
      pool = nil
      lastLine = ""
      return RouteTarget(path: path)
    }
    do {
      if pool?.unchanged(now) != true { pool = try ManagedPool(now: now) }
      guard let pool else { throw ManagedPool.Failure.invalid }
      let group = try ClashController.sync(pool, group: active)
      restore(pool)
      let id = pool.keys[group.name] ?? "empty"
      if lastSelected != id {
        manualUntil = Self.protection(
          previous: lastSelected, available: Set(pool.keys.values), now: now)
        since = now
        lastSelected = id
      }
      return RouteTarget(path: path, line: id, node: group.name)
    } catch {
      pool = nil
      return RouteTarget(path: path, node: active.name, syncError: true)
    }
  }

  func assess(_ target: RouteTarget, result: NetworkSnapshot) async -> NetworkSnapshot? {
    guard !Task.isCancelled, NetworkRoute.current() == target.path else { return nil }
    var report = NetworkSnapshot(route: target.path, samples: result.samples, date: result.date)
    if target.syncError {
      report.monitor = MonitorDetails(
        mode: "Clash TUN", message: "Subscription sync paused",
        line: "", history: [], recheck: false, alert: true)
      return report
    }
    guard !target.line.isEmpty else { return report }
    var group: ClashController.Group?
    if let node = target.node {
      group = ClashController.active()
      guard group?.name == node else { return nil }
    } else if Self.longmaoLine() != target.line {
      return nil
    }
    if lastLine != target.line || now - lastRound > 360 {
      health = RouteHealth()
      lastLine = target.line
    }
    lastRound = now
    health.observe(report)
    var message = health.message
    var recheck = health.recheck
    var alert = health.confirmed
    if message == "Monitoring", let failed = report.samples.first(where: { $0.milliseconds == nil })
    {
      message = PulseLocalization.format("No response from %@", failed.site.rawValue)
    }
    if let group, let pool {
      defer { save(pool) }
      if !Calendar.current.isDateInToday(Date(timeIntervalSince1970: Double(lastSwitch))) {
        switches = 0
      }
      let chat = report.samples.first { $0.site == .chat }?.milliseconds ?? 0
      nodes[target.line, default: NodeStats()].add(chat, now: now)
      var state = health.recheck ? "checking" : "ok"
      if pool.keys.isEmpty {
        state = "empty"
        message = "No eligible subscriptions"
        alert = true
        recheck = false
      } else if now < manualUntil {
        message = "Manual selection protected"
      } else if health.confirmed
        || (health.slow >= 4 && now - max(since, lastSwitch) >= 1800 && !ClashController.busy())
      {
        if let replacement = await replace(group.name, pool: pool, urgent: health.confirmed) {
          lastSelected = pool.keys[replacement] ?? ""
          lastSwitch = now
          since = now
          switches += 1
          nodes[target.line, default: NodeStats()].hold = now + 900
          return nil  // Invalidate the old exit and run the normal six-site probe again.
        }
        state = "failed"
        message = "No healthy replacement confirmed"
      }
      let ready = pool.keys.values.filter { nodes[$0]?.reliable(at: now) == true }.count
      let summary = TunnelSummary(
        provider: pool.providers[group.name] ?? "Clash",
        node: String(group.name.split(separator: " ", maxSplits: 1).last ?? "—"),
        state: state, device: group.device, total: pool.keys.count, ready: ready,
        switches: switches, pid: getpid())
      if summary.valid { report.tunnel = summary }
      report.tunnelSince = Date(timeIntervalSince1970: Double(since))
    }
    guard !Task.isCancelled else { return nil }
    if history == nil { history = RouteHistory.load() }
    history?.add(target.line, samples: report.samples, at: Double(now))
    let defaults = UserDefaults.standard
    if let bytes = try? JSONEncoder().encode(history) {
      defaults.set(bytes, forKey: "routeHistoryV1")
    }
    report.monitor = MonitorDetails(
      mode: group == nil ? "Longmao · alerts only" : "Clash TUN",
      message: message, line: String(target.line.prefix(5)).uppercased(),
      history: history?.rows ?? [],
      recheck: recheck, alert: alert)
    return report
  }

  private func ranked(_ pool: ManagedPool) -> [String] {
    let stats = nodes
    var rows: [(String, Double)] = []
    for (key, id) in pool.keys { rows.append((key, stats[id]?.score ?? 999999)) }
    rows.sort { a, b in
      if a.1 == b.1 { return a.0 < b.0 }
      return a.1 < b.1
    }
    return rows.map { $0.0 }
  }

  private func replace(_ old: String, pool: ManagedPool, urgent: Bool) async -> String? {
    let current = nodes[lastLine]?.score ?? 0
    let candidates = ranked(pool).filter { name in
      guard let id = pool.keys[name], id != lastLine else { return false }
      let stats = nodes[id] ?? NodeStats()
      return stats.hold <= now
        && (urgent || (stats.reliable(at: now) && stats.score < current * 0.65))
    }
    for name in candidates.prefix(3) {
      guard !Task.isCancelled, let id = pool.keys[name], ClashController.active()?.name == old
      else { break }
      let valid = await withTaskGroup(of: Bool.self) { group in
        for site in [NetworkSite.chat, .google, .video] {
          group.addTask { ClashController.delay(name, site) > 0 }
        }
        var ok = true
        for await success in group where !success { ok = false }
        return ok
      }
      if !valid {
        nodes[id, default: NodeStats()].hold = now + 900
        continue
      }
      guard !Task.isCancelled, pool.unchanged(now), urgent || !ClashController.busy(),
        ClashController.choose(from: old, to: name)
      else { break }
      let check = await NetworkProbe.measure(ClashController.mixed)
      guard !Task.isCancelled, ClashController.active()?.name == name else { return nil }
      var verification = RouteHealth()
      verification.observe(check)
      if !verification.recheck && check.region != nil { return name }
      nodes[id, default: NodeStats()].hold = now + 900
      _ = ClashController.choose(from: name, to: old)
      break
    }
    return nil
  }

  func rotate(_ target: RouteTarget, idle: Bool) async {
    guard !Task.isCancelled, let node = target.node, let pool, !health.recheck, !health.confirmed,
      now - lastRotation >= 55, ClashController.active()?.name == node
    else { return }
    lastRotation = now
    var due: [(String, String, Int)] = []
    for (index, name) in ranked(pool).enumerated() {
      guard let key = pool.keys[name], key != target.line else { continue }
      let stat = nodes[key] ?? NodeStats()
      let period = index < 7 ? 240 : (index < 18 ? 600 : 1200)
      if stat.hold <= now && now - stat.last >= period * (idle ? 2 : 1) {
        due.append((name, key, stat.last))
      }
    }
    let batch =
      Array(due.prefix(2)) + Array(due.dropFirst(2).sorted { $0.2 < $1.2 }.prefix(idle ? 1 : 4))
    await withTaskGroup(of: (String, Int).self) { group in
      for (name, key, _) in batch {
        group.addTask(priority: .utility) { (key, ClashController.delay(name, .chat)) }
      }
      for await (key, value) in group where !Task.isCancelled {
        nodes[key, default: NodeStats()].add(value, now: now)
      }
    }
  }
}
