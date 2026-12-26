import AppKit

struct ResourceApplication: Sendable {
  let name: String
  let bundleID: String?
  let path: String
}

struct ResourceReducer {
  private(set) var previous: [ResourceIdentity: ResourceRawProcess] = [:]
  private var previousTime: UInt64?
  private var hostBusy: UInt64 = 0
  private var hostTotal: UInt64 = 0

  mutating func reduce(
    _ sample: ResourceRawSample, network: ResourceNetworkSample,
    applications: [Int32: ResourceApplication], time: UInt64, date: Date
  ) -> ResourceFrame {
    let elapsed = previousTime.flatMap { time > $0 ? Double(time - $0) / 1000 : nil }
    let gap = elapsed == nil || (elapsed ?? 0) > 8
    let hostCPU: Double?
    if !gap, sample.totalTicks > hostTotal, sample.busyTicks >= hostBusy {
      hostCPU = min(
        100, 100 * Double(sample.busyTicks - hostBusy) / Double(sample.totalTicks - hostTotal))
    } else {
      hostCPU = nil
    }
    hostBusy = sample.busyTicks
    hostTotal = sample.totalTicks
    previousTime = time

    let raw = Dictionary(
      sample.processes.map { ($0.id.pid, $0) }, uniquingKeysWith: { _, last in last })
    var roots: [Int32: ResourceApp] = [:]
    for (pid, application) in applications {
      guard let p = raw[pid], ResourceNative.sameExecutable(p.path, application.path) else {
        continue
      }
      roots[pid] = ResourceApp(id: p.id, name: application.name, bundleID: application.bundleID)
    }
    // The workspace can omit an accessory app during startup. Keep our sampler
    // and managed jobs protected even if Pulse is missing from its app list.
    if let own = raw[getpid()], roots[own.id.pid] == nil {
      roots[own.id.pid] = ResourceApp(
        id: own.id, name: "Pulse", bundleID: Bundle.main.bundleIdentifier)
    }
    // Electron can register a nested helper as an app in its own right. Only
    // collapse it when the same bundle actually owns its same-user ancestry.
    for (pid, application) in applications where roots[pid] != nil {
      guard let suffix = application.path.range(of: ".app/Contents/"),
        application.path[suffix.upperBound...].contains(".app/Contents/"),
        var current = raw[pid]
      else { continue }
      let enclosingBundle = String(application.path[..<suffix.upperBound])
      for _ in 0..<32 {
        guard current.parent > 1, let parent = raw[current.parent],
          parent.id.uid == current.id.uid, parent.id.start <= current.id.start,
          parent.id.pid != current.id.pid
        else { break }
        if let ancestor = applications[parent.id.pid], roots[parent.id.pid] != nil,
          ancestor.path.hasPrefix(enclosingBundle)
        {
          roots[pid] = nil
          break
        }
        current = parent
      }
    }
    func owner(_ p: ResourceRawProcess) -> ResourceApp? {
      var current = p
      for _ in 0..<32 {
        if let app = roots[current.id.pid] { return app }
        guard current.parent > 1, let parent = raw[current.parent],
          parent.id.uid == p.id.uid, parent.id.start <= current.id.start,
          parent.id.pid != current.id.pid
        else { break }
        current = parent
      }
      return nil
    }
    func rate(_ current: UInt64?, _ old: UInt64?) -> Double? {
      guard let current, let old, current >= old, let elapsed else { return nil }
      return Double(current - old) / elapsed
    }
    var reads: Double?
    var writes: Double?
    var next = [ResourceIdentity: ResourceRawProcess](minimumCapacity: raw.count)
    var processes = [ResourceProcess]()
    processes.reserveCapacity(raw.count)
    for p in raw.values {
      let prior = gap ? nil : previous[p.id]
      // Swift String equality accepts different Unicode encodings of the same
      // text. Keep the byte-level path check used by the native sampler.
      let old = prior.flatMap { previous in
        let matches = previous.path.withCString { path in
          p.path.withCString { strcmp(path, $0) == 0 }
        }
        return matches ? previous : nil
      }
      let cpu: Double?
      if let seconds = p.cpuSeconds, let before = old?.cpuSeconds, seconds >= before, let elapsed {
        cpu = 100 * (seconds - before) / elapsed
      } else {
        cpu = nil
      }
      let read = rate(p.read, old?.read)
      let written = rate(p.written, old?.written)
      if let read { reads = (reads ?? 0) + read }
      if let written { writes = (writes ?? 0) + written }
      let traffic = old == nil ? nil : network.processes[p.id.pid]
      let usage = ResourceUsage(
        cpu: cpu, memory: p.memory.map { Double($0) }, read: read,
        written: written, download: traffic?.download, upload: traffic?.upload)
      // ResourceNative already reuses the labels of an unchanged process.
      processes.append(
        ResourceProcess(
          id: p.id, name: p.name, path: p.path, app: owner(p), usage: usage))
      next[p.id] = p
    }
    previous = next
    let usage = ResourceUsage(
      cpu: hostCPU, memory: sample.memory.map { Double($0) }, read: reads,
      written: writes, download: network.download, upload: network.upload)
    return ResourceFrame(
      id: time, date: date, usage: usage, pressure: sample.pressure,
      processes: processes, networkUpdated: network.lastUpdate, gap: gap)
  }
}

actor ResourceSampler {
  private let network = ResourceNetwork()
  private var reducer = ResourceReducer()
  private let origin = ContinuousClock.now
  private var started = false

  func sample(applications: [Int32: ResourceApplication]) -> ResourceFrame {
    if !started {
      network.start()
      started = true
    }
    let snapshot = ResourceNative.sample(previous: reducer.previous)
    let delta = origin.duration(to: .now).components
    let now = UInt64(delta.seconds * 1000 + delta.attoseconds / 1_000_000_000_000_000)
    return reducer.reduce(
      snapshot, network: network.snapshot(), applications: applications,
      time: now, date: Date())
  }

  func reset() {
    network.stop()
    reducer = ResourceReducer()
    started = false
  }
}
