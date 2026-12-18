import Combine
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
  private var isVisible = false
  private var generation = 0
  private var refreshTask: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var lastStart: Date?
  private var store: SCDynamicStore?
  private var changes: AnyCancellable?
  nonisolated private static let pathChanged = Notification.Name("PulseNetworkPathChanged")

  init(
    snapshot: NetworkSnapshot? = nil,
    route: @escaping () -> NetworkRoute = NetworkRoute.current,
    now: @escaping () -> Date = Date.init,
    measure:
      @escaping @Sendable (NetworkRoute, @escaping NetworkProbe.OnExit) async -> NetworkSnapshot =
      NetworkProbe.measure
  ) {
    self.snapshot = snapshot
    self.route = route
    self.now = now
    self.measure = measure
    lastStart = snapshot?.date
  }

  // The app owns this subscription. Closed popovers invalidate the cache without
  // making requests, even when a proxy changes while its port stays the same.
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

  func setVisible(_ visible: Bool) {
    guard visible != isVisible else { return }
    isVisible = visible
    if visible { refresh(force: false) } else { cancel() }
  }

  func invalidate() {
    cancel()
    snapshot = nil
    lastStart = nil
    guard isVisible else { return }
    // Network changes arrive in bursts. Discard the old IP immediately.
    schedule(after: 0.4)
  }

  private func cancel() {
    generation += 1
    refreshTask?.cancel()
    refreshTask = nil
    timer?.cancel()
    timer = nil
    if isRefreshing {
      snapshot = nil
      lastStart = nil
    }
    isRefreshing = false
  }

  private func schedule(after seconds: TimeInterval) {
    timer?.cancel()
    timer = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
      guard !Task.isCancelled else { return }
      self?.refresh(force: true)
    }
  }

  func refresh(force: Bool = true) {
    guard isVisible, !isRefreshing else { return }
    let path = route()
    let start = now()
    if snapshot?.route != path { snapshot = nil }
    if !force, snapshot != nil, let lastStart {
      let age = start.timeIntervalSince(lastStart)
      if age >= 0, age < 30 {
        schedule(after: 30 - age)
        return
      }
    }
    lastStart = start
    schedule(after: 30)
    if path == .unavailable {
      snapshot = NetworkSnapshot(route: path, samples: [], date: start)
      return
    }
    generation += 1
    let ticket = generation
    isRefreshing = true
    refreshTask = Task { [weak self, measure] in
      let result = await measure(path) { [weak self] edge in
        guard let self, self.generation == ticket, self.isVisible, self.route() == path else {
          return
        }
        // Show the country as soon as trace returns. Never combine the old exit's
        // response times with a different address observed on the same port.
        if self.snapshot?.exit != edge.exit {
          self.snapshot = NetworkSnapshot(route: path, samples: [edge])
        }
      }
      guard let self, !Task.isCancelled, self.generation == ticket, self.isVisible else { return }
      guard self.route() == path else {
        self.invalidate()
        return
      }
      self.snapshot = result
      self.isRefreshing = false
      self.refreshTask = nil
    }
  }
}
