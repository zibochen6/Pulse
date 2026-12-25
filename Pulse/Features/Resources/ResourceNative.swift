import Foundation

enum ResourceNative {
  static func sample() -> ResourceRawSample {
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
      let path = String(validatingCString: row.path) ?? ""
      let name = path.split(separator: "/").last.map(String.init) ?? String(cString: row.name)
      processes.append(
        ResourceRawProcess(
          id: key(row), parent: row.parent, name: name, path: path,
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
