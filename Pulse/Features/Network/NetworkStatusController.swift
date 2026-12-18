import Combine
import CoreGraphics
import Foundation
import SystemConfiguration

@MainActor
final class NetworkStatusController: ObservableObject {
  @Published private(set) var snapshot: NetworkSnapshot?
  @Published private(set) var isRefreshing = false
  private let route: () -> NetworkRoute
  private let measure:
    @Sendable (NetworkRoute, @escaping NetworkProbe.OnExit) async -> NetworkSnapshot
  private let now: () -> Date
  typealias SharedReader = @Sendable (NetworkRoute, Date, Bool, Date?) async -> NetworkSnapshot?
  private let shared: SharedReader
  private let trace: @Sendable (NetworkRoute) async -> NetworkExit?
  private let conservePower: () -> Bool
  private var background = false
  private var sleeping = false
  private var failures = 0
  private var invalidatedAt: Date?
  private var interim = false
  private var traceDate: Date?
  private var isVisible = false
  private var generation = 0
  private var refreshTask: Task<Void, Never>?
  private lazy var timer = RefreshDeadline { [weak self] in self?.refresh(force: false) }
  private var lastStart: Date?
  private var store: SCDynamicStore?
  private var changes: AnyCancellable?
  nonisolated private static let pathChanged = Notification.Name("PulseNetworkPathChanged")

  init(
    snapshot: NetworkSnapshot? = nil,
    route: @escaping () -> NetworkRoute = NetworkRoute.current,
    now: @escaping () -> Date = Date.init,
    shared: @escaping SharedReader = { _, _, _, _ in nil },
    trace: @escaping @Sendable (NetworkRoute) async -> NetworkExit? = NetworkProbe.trace,
    conservePower: @escaping () -> Bool = NetworkStatusController.shouldConservePower,
    measure:
      @escaping @Sendable (NetworkRoute, @escaping NetworkProbe.OnExit) async -> NetworkSnapshot =
      NetworkProbe.measure
  ) {
    self.snapshot = snapshot
    self.route = route
    self.now = now
    self.shared = shared
    self.trace = trace
    self.conservePower = conservePower
    self.measure = measure
    lastStart = snapshot?.date
  }

  nonisolated static func shouldConservePower() -> Bool {
    if ProcessInfo.processInfo.isLowPowerModeEnabled { return true }
    return [CGEventType.keyDown, .mouseMoved, .leftMouseDown, .scrollWheel].allSatisfy {
      CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 300
    }
  }

  // A change can invalidate an exit without changing the proxy port.
  func observePath() {
    guard store == nil,
      let store = SCDynamicStoreCreate(
        nil, "Pulse Network" as CFString,
        { _, _, _ in
          NotificationCenter.default.post(name: NetworkStatusController.pathChanged, object: nil)
        }, nil)
    else { return }
    let keys = [
      "State:/Network/Global/Proxies", "State:/Network/Global/IPv4",
      "State:/Network/Global/IPv6", "State:/Network/Global/DNS",
    ]
    let patterns = ["State:/Network/Interface/[^/]+/(Link|AirPort|IPv4|IPv6)"]
    guard SCDynamicStoreSetNotificationKeys(store, keys as CFArray, patterns as CFArray),
      SCDynamicStoreSetDispatchQueue(store, .main)
    else { return }
    self.store = store
    changes = NotificationCenter.default.publisher(for: Self.pathChanged)
      .sink { [weak self] _ in self?.invalidate() }
  }

  private var enabled: Bool { !sleeping && (background || isVisible) }

  func setBackgroundEnabled(_ enabled: Bool) {
    guard enabled != background else { return }
    background = enabled
    if self.enabled { refresh(force: false) } else { cancel() }
  }

  func setSleeping(_ sleeping: Bool) {
    self.sleeping = sleeping
    invalidate()
  }

  func setVisible(_ visible: Bool) {
    guard visible != isVisible else { return }
    isVisible = visible
    if !enabled {
      cancel()
      return
    }
    if visible { refresh(force: false) }
  }

  func invalidate() {
    cancel()
    snapshot = nil
    lastStart = nil
    traceDate = nil
    failures = 0
    invalidatedAt = now()
    if enabled { schedule(after: 0.4) }
  }

  private func cancel() {
    generation &+= 1
    refreshTask?.cancel()
    refreshTask = nil
    timer.clear()
    if interim {
      snapshot = nil
      lastStart = nil
      interim = false
    }
    if isRefreshing { isRefreshing = false }
  }

  private func schedule(after seconds: TimeInterval) {
    guard enabled else { return }
    timer.schedule(after: seconds, tolerance: min(seconds / 10, 5))
  }

  static func interval(idle: Bool, failures: Int) -> TimeInterval {
    idle ? 300 : [60, 120, 240, 300][min(3, max(0, failures))]
  }

  func refresh(force: Bool = true) {
    guard enabled, refreshTask == nil else { return }
    let path = route()
    let start = now()
    let idle = !isVisible && conservePower()
    if snapshot?.route != path {
      snapshot = nil
      traceDate = nil
      lastStart = nil
      failures = 0
    }
    let period = Self.interval(idle: idle, failures: failures)
    let age = lastStart.map { start.timeIntervalSince($0) } ?? .infinity
    let cached = !force && snapshot != nil && age >= 0 && age < period
    // A node can change without a macOS path event. Recheck the local label on
    // reopen, but do not turn quick open/close cycles into network requests.
    let checkLine =
      isVisible && snapshot?.sharedLine != nil && (age >= 10 || !recentTrace(at: start))
    if cached && !checkLine {
      schedule(after: period - age)
      return
    }
    if path == .unavailable {
      snapshot = NetworkSnapshot(route: path, samples: [], date: start)
      lastStart = start
      schedule(after: period)
      return
    }
    timer.clear()
    generation &+= 1
    let ticket = generation
    if isVisible { isRefreshing = true }
    refreshTask = Task { [weak self, measure, trace, shared, invalidatedAt] in
      let reused = force ? nil : await shared(path, start, idle, invalidatedAt)
      guard !Task.isCancelled, self?.generation == ticket else { return }
      if var result = reused, result.route == path {
        guard let self, self.route() == path else {
          self?.invalidate()
          return
        }
        if self.snapshot?.sharedLine != result.sharedLine
          || self.snapshot?.sharedRegion != result.sharedRegion
        {
          self.traceDate = nil
        }
        if self.recentTrace(at: start) {
          result.attach(self.snapshot?.exit)
        }
        if self.snapshot != result { self.snapshot = result }
        if self.isVisible && !self.recentTrace(at: start) {
          let address = await trace(path)
          guard !Task.isCancelled, self.generation == ticket else { return }
          self.traceDate = self.now()
          if let address, let region = result.sharedRegion, region != address.region {
            // A proxy can switch nodes in place while a trace is in flight.
            self.invalidate()
            return
          }
          result.attach(address)
        }
        self.finish(result, started: start, ticket: ticket)
      } else {
        let result = await measure(path) { [weak self] edge in
          guard let self, self.generation == ticket, self.isVisible, self.route() == path else {
            return
          }
          if self.snapshot?.exit != edge.exit {
            self.interim = true
            self.snapshot = NetworkSnapshot(route: path, samples: [edge])
          }
        }
        self?.finish(result, started: start, ticket: ticket)
      }
    }
  }

  private func recentTrace(at date: Date) -> Bool {
    guard let traceDate else { return false }
    return (0..<60).contains(date.timeIntervalSince(traceDate))
  }

  private func finish(_ result: NetworkSnapshot, started: Date, ticket: Int) {
    guard !Task.isCancelled, generation == ticket, enabled else { return }
    guard route() == result.route else {
      invalidate()
      return
    }
    interim = false
    if result.sharedLine == nil { traceDate = nil }
    if snapshot != result { snapshot = result }
    lastStart = started
    failures = result.samples.allSatisfy { $0.milliseconds == nil } ? min(3, failures + 1) : 0
    if isRefreshing { isRefreshing = false }
    refreshTask = nil
    schedule(
      after: max(
        1,
        Self.interval(idle: !isVisible && conservePower(), failures: failures)
          - now().timeIntervalSince(started)))
  }
}

extension NetworkSnapshot {
  fileprivate mutating func attach(_ address: NetworkExit?) {
    guard let i = samples.firstIndex(where: { $0.site == .edge }) else { return }
    samples[i].exit = address
  }
}
