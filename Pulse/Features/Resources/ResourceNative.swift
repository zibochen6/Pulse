import Foundation

enum ResourceNative {
  static func sample(previous: [ResourceIdentity: ResourceRawProcess] = [:]) -> ResourceRawSample {
    let host = pr_host()
    let pressure: ResourcePressure?
    switch host.pressure {
    case 1: pressure = .normal
    case 2: pressure = .warning
    case 4: pressure = .critical
    default: pressure = nil
    }
    var processes: [ResourceRawProcess] = []
    processes.reserveCapacity(1024)
    pr_enumerate { row in
      let id = key(row)
      let (name, path) = labels(path: row.path, name: row.name, prior: previous[id])
      processes.append(
        ResourceRawProcess(
          id: id, parent: row.parent, name: name, path: path,
          cpuSeconds: row.hasUsage ? row.cpuSeconds : nil,
          memory: row.hasUsage ? row.memory : nil,
          read: row.hasUsage ? row.read : nil,
          written: row.hasUsage ? row.written : nil
        ))
    }
    return ResourceRawSample(
      busyTicks: host.busyTicks, totalTicks: host.totalTicks,
      memory: host.memory == 0 ? nil : host.memory, pressure: pressure, processes: processes)
  }

  // The caller matches pid, start time and uid. An exec can still change
  // the path, and an unavailable path must use the current kernel name.
  static func labels(
    path bytes: UnsafePointer<CChar>, name fallback: UnsafePointer<CChar>,
    prior: ResourceRawProcess?
  ) -> (name: String, path: String) {
    if let prior, bytes.pointee != 0, !prior.path.hasSuffix("/"),
      prior.path.withCString({ strcmp($0, bytes) == 0 })
    {
      return (prior.name, prior.path)
    }
    let path = String(validatingCString: bytes) ?? ""
    let name = path.split(separator: "/").last.map(String.init) ?? String(cString: fallback)
    return (name, path)
  }

  static func identity(pid: Int32) -> ResourceIdentity? {
    var result: ResourceIdentity?
    _ = pr_inspect(pid) { result = key($0) }
    return result
  }

  static func sameExecutable(_ lhs: String, _ rhs: String) -> Bool {
    guard lhs.hasPrefix("/"), rhs.hasPrefix("/") else { return false }
    return lhs == rhs
      || URL(fileURLWithPath: lhs).resolvingSymlinksInPath().path
        == URL(fileURLWithPath: rhs).resolvingSymlinksInPath().path
  }

  static func matches(_ target: ResourceProcess) -> Bool {
    var matches = false
    _ = pr_inspect(target.id.pid) { row in
      matches =
        key(row) == target.id && !target.path.isEmpty
        && String(validatingCString: row.path) == target.path
    }
    return matches
  }

  private static func key(_ row: PRProcess) -> ResourceIdentity {
    ResourceIdentity(pid: row.pid, start: row.start, uid: row.uid)
  }
}
