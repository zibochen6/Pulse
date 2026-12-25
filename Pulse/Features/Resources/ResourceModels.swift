import Foundation

struct ResourceIdentity: Hashable, Sendable {
  let pid: Int32
  /// Microseconds since the Unix epoch. PID alone is not an identity.
  let start: UInt64
  let uid: UInt32
}

struct ResourceApp: Hashable, Sendable {
  let id: ResourceIdentity
  let name: String
  let bundleID: String?
}

enum ResourcePressure: Int, Sendable {
  case normal, warning, critical
}

struct ResourceRawProcess: Sendable {
  let id: ResourceIdentity
  let parent: Int32
  let name: String
  let path: String
  let cpuSeconds: Double?
  let memory: UInt64?
  let read: UInt64?
  let written: UInt64?
}

struct ResourceRawSample: Sendable {
  let busyTicks: UInt64
  let totalTicks: UInt64
  let memory: UInt64?
  let pressure: ResourcePressure?
  let processes: [ResourceRawProcess]
}

struct ResourceUsage: Hashable, Sendable {
  let cpu: Double?
  let memory: Double?
  let read: Double?
  let written: Double?
  let download: Double?
  let upload: Double?
  var partial = false

  static func sum(_ processes: [ResourceProcess]) -> Self {
    var incomplete = false
    func total(_ key: KeyPath<ResourceUsage, Double?>) -> Double? {
      var result: Double?
      for process in processes {
        if let value = process.usage[keyPath: key] {
          result = (result ?? 0) + value
        } else {
          incomplete = true
        }
      }
      return result
    }
    return Self(
      cpu: total(\.cpu), memory: total(\.memory), read: total(\.read),
      written: total(\.written), download: total(\.download), upload: total(\.upload),
      partial: incomplete)
  }
}

struct ResourceProcess: Identifiable, Hashable, Sendable {
  let id: ResourceIdentity
  let name: String
  let path: String
  let app: ResourceApp?
  let usage: ResourceUsage
  var isApp: Bool { app?.id == id }
  var displayName: String { isApp ? app?.name ?? name : name }

  func matchesLive(_ other: ResourceProcess) -> Bool {
    id == other.id && id.start != 0 && !path.isEmpty && path == other.path && name == other.name
      && app?.id == other.app?.id && app?.bundleID == other.app?.bundleID
  }
}

struct ResourceRow: Identifiable, Sendable {
  var id: ResourceIdentity { target.id }
  let target: ResourceProcess
  let children: [ResourceProcess]
  let usage: ResourceUsage
  let name: String
}

struct ResourceFrame: Identifiable, Sendable {
  let id: UInt64
  let date: Date
  let usage: ResourceUsage
  let pressure: ResourcePressure?
  let processes: [ResourceProcess]
  let networkUpdated: Date?
  let gap: Bool

  func rows(grouped: Bool) -> [ResourceRow] {
    func single(_ p: ResourceProcess) -> ResourceRow {
      ResourceRow(target: p, children: [], usage: p.usage, name: p.name)
    }
    guard grouped else { return processes.map(single) }
    var families: [ResourceIdentity: [ResourceProcess]] = [:]
    var rows = [ResourceRow]()
    for p in processes {
      if let app = p.app {
        families[app.id, default: []].append(p)
      } else {
        rows.append(single(p))
      }
    }
    for (id, members) in families {
      guard let main = members.first(where: { $0.id == id }), let app = main.app else {
        rows += members.map(single)
        continue
      }
      rows.append(
        ResourceRow(
          target: main, children: members.count > 1 ? members : [],
          usage: members.count > 1 ? .sum(members) : main.usage, name: app.name))
    }
    return rows
  }
}

enum ResourceAction: Equatable {
  case waiting(ResourceProcess)
  case unresponsive(ResourceProcess)
  case failed(String)
  case exited(String)
}
