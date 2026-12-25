import Darwin
import Foundation

struct ResourceTraffic: Sendable, Equatable {
  let download: Double?
  let upload: Double?
}

struct ResourceNetworkSample: Sendable {
  let download: Double?
  let upload: Double?
  let processes: [Int32: ResourceTraffic]
  let lastUpdate: Date?

  static let empty = Self(download: nil, upload: nil, processes: [:], lastUpdate: nil)
}

struct ResourceByteCounts: Sendable, Equatable {
  let incoming: UInt64
  let outgoing: UInt64

  func rate(since old: Self, elapsed: TimeInterval) -> ResourceTraffic? {
    guard elapsed > 0, elapsed < 5, incoming >= old.incoming, outgoing >= old.outgoing else {
      return nil
    }
    return ResourceTraffic(
      download: Double(incoming - old.incoming) / elapsed,
      upload: Double(outgoing - old.outgoing) / elapsed)
  }
}

// The process rows can include traffic through proxies and virtual interfaces. Read independent
// 64-bit interface counters for the overview so a forwarded byte is not counted for every hop.
enum ResourceInterfaces {
  static func counters() -> [UInt16: ResourceByteCounts] {
    var query = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
    var count = 0
    guard sysctl(&query, UInt32(query.count), nil, &count, nil, 0) == 0, count > 0 else {
      return [:]
    }
    var buffer = [UInt8](repeating: 0, count: count)
    guard sysctl(&query, UInt32(query.count), &buffer, &count, nil, 0) == 0 else { return [:] }
    var result = [UInt16: ResourceByteCounts]()
    buffer.withUnsafeBytes { bytes in
      var offset = 0
      while offset + 4 <= count {
        let size = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        guard size >= 4, offset + size <= count else { break }
        defer { offset += size }
        guard bytes[offset + 3] == RTM_IFINFO2, size >= MemoryLayout<if_msghdr2>.size else {
          continue
        }
        let info = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
        let flags = IFF_UP | IFF_RUNNING
        guard info.ifm_flags & flags == flags else { continue }
        var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
        guard let interface = if_indextoname(UInt32(info.ifm_index), &name),
          String(cString: interface).hasPrefix("en")
        else { continue }
        result[info.ifm_index] = ResourceByteCounts(
          incoming: info.ifm_data.ifi_ibytes, outgoing: info.ifm_data.ifi_obytes)
      }
    }
    return result
  }

  static func rate(
    _ current: [UInt16: ResourceByteCounts], since old: [UInt16: ResourceByteCounts],
    elapsed: TimeInterval
  ) -> ResourceTraffic? {
    guard !current.isEmpty, current.keys == old.keys else { return nil }
    var incoming = 0.0
    var outgoing = 0.0
    for (id, counts) in current {
      guard let previous = old[id], let traffic = counts.rate(since: previous, elapsed: elapsed),
        let down = traffic.download, let up = traffic.upload
      else { return nil }
      incoming += down
      outgoing += up
    }
    return ResourceTraffic(download: incoming, upload: outgoing)
  }
}

// nettop repeats its CSV header for each report, but emits no end-of-frame marker. The reader
// passes newline-terminated rows and closes each report after a short idle interval.
struct ResourceNetworkParser {
  private var columns: (input: Int, output: Int, width: Int)?
  private var rows = [Int32: ResourceByteCounts]()
  private var previous = [Int32: ResourceByteCounts]()
  private(set) var previousTime: TimeInterval?

  mutating func append(_ line: Substring) {
    var fields = line.split(separator: ",", omittingEmptySubsequences: false)
    if fields.last == "" { fields.removeLast() }
    if line.hasPrefix(",") {
      columns = nil
      rows.removeAll(keepingCapacity: true)
      if let input = fields.firstIndex(of: "bytes_in"),
        let output = fields.firstIndex(of: "bytes_out")
      {
        columns = (input, output, fields.count)
      }
      return
    }
    guard let columns else { return }
    // Process names can contain dots or commas. Read numeric columns relative to the end.
    let extra = fields.count - columns.width
    guard extra >= 0, let dot = fields[extra].lastIndex(of: "."),
      let pid = Int32(fields[extra][fields[extra].index(after: dot)...]), pid > 0,
      let incoming = UInt64(fields[columns.input + extra]),
      let outgoing = UInt64(fields[columns.output + extra])
    else { return }
    rows[pid] = ResourceByteCounts(incoming: incoming, outgoing: outgoing)
  }

  mutating func finish(at time: TimeInterval) -> [Int32: ResourceTraffic]? {
    guard columns != nil, !rows.isEmpty else { return nil }
    columns = nil
    defer {
      previous = rows
      previousTime = time
      rows = [:]
    }
    guard let previousTime else { return nil }
    var rates = [Int32: ResourceTraffic]()
    for (pid, counts) in rows {
      if let old = previous[pid] {
        rates[pid] = counts.rate(since: old, elapsed: time - previousTime)
      }
    }
    return rates.isEmpty ? nil : rates
  }
}

// nettop and the host counters update about once a second, while background snapshots are
// farther apart. Accumulate all complete intervals so a burst between snapshots is retained.
struct ResourceRateWindow<Key: Hashable> {
  private var bytes = [Key: (down: Double, up: Double)]()
  private var duration: TimeInterval = 0
  private var latest = [Key: ResourceTraffic]()
  private var lastTime: TimeInterval = 0

  mutating func append(_ rates: [Key: ResourceTraffic], elapsed: TimeInterval, now: TimeInterval) {
    guard !rates.isEmpty, elapsed > 0, elapsed < 5 else {
      self = Self()
      return
    }
    if duration > 8 { self = Self() }
    latest = rates
    lastTime = now
    duration += elapsed
    for (key, traffic) in rates {
      guard let down = traffic.download, let up = traffic.upload else { continue }
      bytes[key, default: (0, 0)].down += down * elapsed
      bytes[key, default: (0, 0)].up += up * elapsed
    }
  }

  mutating func snapshot(at now: TimeInterval) -> [Key: ResourceTraffic] {
    guard now - lastTime < 5 else {
      self = Self()
      return [:]
    }
    guard duration > 0 else { return latest }
    defer {
      bytes.removeAll(keepingCapacity: true)
      duration = 0
    }
    return bytes.mapValues {
      ResourceTraffic(download: $0.down / duration, upload: $0.up / duration)
    }
  }
}

// Only the snapshot windows cross queues. A utility queue owns all helper, parser and timer state.
final class ResourceNetwork: @unchecked Sendable {
  private let queue = DispatchQueue(label: "Pulse.ResourceNetwork", qos: .utility)
  private let lock = NSLock()
  private var host = ResourceRateWindow<Int>()
  private var rates = ResourceRateWindow<Int32>()
  private var lastUpdate: Date?
  private var enabled = false
  private var timer: DispatchSourceTimer?
  private var reader: DispatchSourceRead?
  private var process: Process?
  private var parser = ResourceNetworkParser()
  private var buffer = Data()
  private var flush: DispatchWorkItem?
  private var retryAfter = 0.0
  private var lastReport = 0.0
  private var previousHost = [UInt16: ResourceByteCounts]()
  private var hostTime = 0.0

  func start() {
    lock.withLock {
      guard !enabled else { return }
      enabled = true
      queue.async { [self] in
        let tick = DispatchSource.makeTimerSource(queue: queue)
        tick.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(100))
        tick.setEventHandler { [weak self] in self?.update() }
        timer = tick
        tick.resume()
      }
    }
  }

  func stop() {
    lock.withLock {
      guard enabled else { return }
      enabled = false
      clear()
      queue.async { [self] in
        timer?.cancel()
        timer = nil
        stopReader()
        retryAfter = 0
        previousHost = [:]
        lock.withLock { clear() }
      }
    }
  }

  private func clear() {
    host = ResourceRateWindow()
    rates = ResourceRateWindow()
    lastUpdate = nil
  }

  deinit {
    timer?.cancel()
    stopReader()
  }

  func snapshot() -> ResourceNetworkSample {
    lock.withLock {
      guard enabled else { return .empty }
      let now = ProcessInfo.processInfo.systemUptime
      let total = host.snapshot(at: now)[0]
      return ResourceNetworkSample(
        download: total?.download, upload: total?.upload, processes: rates.snapshot(at: now),
        lastUpdate: lastUpdate)
    }
  }

  private func update() {
    let now = ProcessInfo.processInfo.systemUptime
    let current = ResourceInterfaces.counters()
    let elapsed = now - hostTime
    let traffic = ResourceInterfaces.rate(current, since: previousHost, elapsed: elapsed)
    previousHost = current
    hostTime = now
    lock.withLock { host.append(traffic.map { [0: $0] } ?? [:], elapsed: elapsed, now: now) }
    if let process, !process.isRunning || now - lastReport >= 5 { stopReader() }
    if process == nil, now >= retryAfter {
      retryAfter = now + 15
      startReader()
    }
  }

  private func startReader() {
    // A normal pipe delays output until nettop fills its stdio buffer, while EOF on stdin
    // makes nettop spin. script supplies a controlling PTY and reaps nettop even if Pulse
    // exits abruptly. The transcript goes to /dev/null and no user input is accepted.
    let output = Pipe()
    let child = Process()
    child.executableURL = URL(fileURLWithPath: "/usr/bin/script")
    child.arguments = [
      "-q", "/dev/null", "/usr/bin/nettop", "-P", "-n", "-x", "-L", "0", "-s", "1", "-J",
      "bytes_in,bytes_out",
    ]
    child.standardOutput = output
    child.standardError = FileHandle.nullDevice
    child.standardInput = Pipe()
    let handle = output.fileHandleForReading
    let fd = handle.fileDescriptor
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return }
    do { try child.run() } catch { return }
    process = child
    lastReport = ProcessInfo.processInfo.systemUptime
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setEventHandler { [weak self, weak child] in
      guard let self, let child, self.process === child else { return }
      self.readRows(fd)
    }
    source.setCancelHandler { try? handle.close() }
    reader = source
    source.resume()
  }

  private func readRows(_ fd: Int32) {
    var chunk = [UInt8](repeating: 0, count: 16384)
    let count = read(fd, &chunk, chunk.count)
    guard count > 0 else {
      if count == 0 || (errno != EAGAIN && errno != EINTR) {
        stopReader()
      }
      return
    }
    buffer.append(contentsOf: chunk.prefix(count))
    guard buffer.count < 1_048_576 else {
      stopReader()
      return
    }
    flush?.cancel()
    let item = DispatchWorkItem { [weak self] in self?.consumeReport() }
    flush = item
    queue.asyncAfter(deadline: .now() + .milliseconds(80), execute: item)
  }

  private func consumeReport() {
    guard let end = buffer.lastIndex(of: 10) else { return }
    let report = String(decoding: buffer[...end], as: UTF8.self)
    buffer.removeSubrange(...end)
    for line in report.split(whereSeparator: \.isNewline) { parser.append(line) }
    let now = ProcessInfo.processInfo.systemUptime
    let elapsed = now - (parser.previousTime ?? now)
    let reportRates = parser.finish(at: now) ?? [:]
    lock.withLock {
      rates.append(reportRates, elapsed: elapsed, now: now)
      if !reportRates.isEmpty {
        lastReport = now
        lastUpdate = Date()
      }
    }
  }

  private func stopReader() {
    flush?.cancel()
    flush = nil
    reader?.cancel()
    reader = nil
    if let input = process?.standardInput as? Pipe { try? input.fileHandleForWriting.close() }
    process = nil
    parser = ResourceNetworkParser()
    buffer = Data()
    lock.withLock { rates = ResourceRateWindow() }
  }
}
