import Foundation

struct ResourceIdentity: Hashable, Sendable {
  let pid: Int32
  let uid: UInt32
  /// Microseconds since the Unix epoch. PID alone is not an identity.
  let start: UInt64

  init(pid: Int32, start: UInt64, uid: UInt32) {
    self.pid = pid
    self.start = start
    self.uid = uid
  }
}

/// All members of an app family can share the same immutable owner within a frame.
final class ResourceApp: Hashable, Sendable {
  let id: ResourceIdentity
  let name: String
  let bundleID: String?

  init(id: ResourceIdentity, name: String, bundleID: String?) {
    self.id = id
    self.name = name
    self.bundleID = bundleID
  }

  static func == (lhs: ResourceApp, rhs: ResourceApp) -> Bool {
    lhs.id == rhs.id && lhs.name == rhs.name && lhs.bundleID == rhs.bundleID
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
    hasher.combine(name)
    hasher.combine(bundleID)
  }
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
  // Store the presence flags together to avoid six separately padded Double?
  // values per process per frame. Every Double bit pattern remains available.
  private let cpuValue, memoryValue, readValue, writtenValue, downloadValue, uploadValue: Double
  private let hasCPU, hasMemory, hasRead, hasWritten, hasDownload, hasUpload: Bool
  let partial: Bool

  init(
    cpu: Double?, memory: Double?, read: Double?, written: Double?,
    download: Double?, upload: Double?, partial: Bool = false
  ) {
    cpuValue = cpu ?? 0
    memoryValue = memory ?? 0
    readValue = read ?? 0
    writtenValue = written ?? 0
    downloadValue = download ?? 0
    uploadValue = upload ?? 0
    hasCPU = cpu != nil
    hasMemory = memory != nil
    hasRead = read != nil
    hasWritten = written != nil
    hasDownload = download != nil
    hasUpload = upload != nil
    self.partial = partial
  }

  var cpu: Double? { hasCPU ? cpuValue : nil }
  var memory: Double? { hasMemory ? memoryValue : nil }
  var read: Double? { hasRead ? readValue : nil }
  var written: Double? { hasWritten ? writtenValue : nil }
  var download: Double? { hasDownload ? downloadValue : nil }
  var upload: Double? { hasUpload ? uploadValue : nil }

  static func sum(_ processes: [ResourceProcess]) -> Self {
    var incomplete = false
    var cpu: Double?
    var memory: Double?
    var read: Double?
    var written: Double?
    var download: Double?
    var upload: Double?
    func add(_ value: Double?, to total: inout Double?) {
      if let value {
        total = (total ?? 0) + value
      } else {
        incomplete = true
      }
    }
    for process in processes {
      let usage = process.usage
      add(usage.cpu, to: &cpu)
      add(usage.memory, to: &memory)
      add(usage.read, to: &read)
      add(usage.written, to: &written)
      add(usage.download, to: &download)
      add(usage.upload, to: &upload)
    }
    return Self(
      cpu: cpu, memory: memory, read: read, written: written, download: download,
      upload: upload, partial: incomplete)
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
