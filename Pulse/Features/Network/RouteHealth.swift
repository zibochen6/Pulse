import CryptoKit
import Foundation

func routeDigest(_ value: String) -> String {
  SHA256.hash(data: Data(value.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
}

struct RouteHealth {
  var outages = 0, chatFailures = 0, slow = 0, excluded = 0
  var confirmed: Bool { outages >= 2 || chatFailures >= 3 || excluded >= 2 }
  var recheck: Bool { !confirmed && (outages + chatFailures + excluded > 0) }
  var message: String {
    if excluded >= 2 { return "Check the exit region" }
    if outages >= 2 { return "Multiple sites are unreachable" }
    if chatFailures >= 3 { return "ChatGPT repeatedly unreachable" }
    if recheck { return "Rechecking this route" }
    return slow >= 4 ? "Persistent high latency" : "Monitoring"
  }

  mutating func observe(_ result: NetworkSnapshot) {
    let failed = Set(result.samples.filter { $0.milliseconds == nil }.map(\.site))
    let families: [Set<NetworkSite>] = [[.google, .video, .gravity], [.chat], [.github], [.edge]]
    let independent = families.filter { !$0.isDisjoint(with: failed) }.count
    let outage = independent >= 2 && (failed.count >= 3 || failed.contains(.chat))
    outages = outage ? outages + 1 : 0
    chatFailures = failed.contains(.chat) ? chatFailures + 1 : 0
    slow = (result.median ?? 0) > 2500 ? slow + 1 : 0
    excluded = ["CN", "HK", "TW", "MO"].contains(result.region ?? "") ? excluded + 1 : 0
  }
}

struct NodeStats: Codable {
  var values: [Int] = []
  var last = 0, hold = 0
  mutating func add(_ ms: Int, now: Int) {
    if ms == 0 && values.last == 0 { hold = now + 1800 }
    if ms > 0 { hold = 0 }
    last = now
    values = Array((values + [ms]).suffix(8))
  }
  var score: Double {
    let ok = values.filter { $0 > 0 }.sorted()
    guard let lo = ok.first, let hi = ok.last else { return 1e6 }
    let loss = Double(values.count - ok.count) / Double(values.count)
    return Double(ok[ok.count / 2]) + Double(hi - lo) * 0.6 + 3500 * loss + (ok.count < 3 ? 600 : 0)
  }
  func reliable(at now: Int) -> Bool {
    values.count >= 2 && hold <= now && (0...1800).contains(now - last)
      && !values.suffix(2).contains(0) && values.filter { $0 == 0 }.count * 5 <= values.count
  }
}

// Hourly aggregates only. Never persist IP addresses, site responses or node names.
struct RouteHistory: Codable {
  struct Bucket: Codable {
    var start: Double
    var count = 0, success = 0, ms = 0
  }
  struct Legacy: Decodable {
    struct Profile: Decodable { let buckets: [Bucket] }
    let profiles: [String: Profile]
  }
  var entries: [String: [Bucket]] = [:]
  mutating func add(_ key: String, samples: [NetworkReading], at now: Double) {
    for name in Array(entries.keys) {
      let recent = entries[name, default: []].filter { (0..<604800).contains(now - $0.start) }
      entries[name] = recent.isEmpty ? nil : recent
    }
    var line = entries[key, default: []]
    var bucket = Bucket(start: now)
    if let last = line.last, now - last.start < 3600 { bucket = line.removeLast() }
    bucket.count += samples.count
    let values = samples.compactMap(\.milliseconds)
    bucket.success += values.count
    bucket.ms += values.reduce(0, +)
    entries[key] = line + [bucket]
  }
  var rows: [String] {
    entries.sorted { ($0.value.last?.start ?? 0) > ($1.value.last?.start ?? 0) }.prefix(12).map {
      key, line in
      let count = line.map(\.count).reduce(0, +)
      let ok = line.map(\.success).reduce(0, +)
      let ms = line.map(\.ms).reduce(0, +)
      let latency = ok == 0 ? "—" : "\(ms / ok) ms"
      return "\(key.prefix(5).uppercased())  ·  \(ok * 100 / max(1,count))%  ·  \(latency)"
    }
  }
  static func load() -> Self {
    if let data = UserDefaults.standard.data(forKey: "routeHistoryV1"),
      let saved = try? JSONDecoder().decode(Self.self, from: data)
    {
      return saved
    }
    let url = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/LongmaoGuard/history.json")
    var history = Self()
    if let bytes = try? Data(contentsOf: url), bytes.count < 2_000_000,
      let old = try? JSONDecoder().decode(Legacy.self, from: bytes)
    {
      for (key, profile) in old.profiles {
        guard let id = key.split(separator: ":").last, id.count == 20, id.allSatisfy(\.isHexDigit)
        else { continue }
        history.entries[String(id), default: []] += profile.buckets
      }
    }
    return history
  }
}
