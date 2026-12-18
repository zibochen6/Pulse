import Foundation

/// One reusable, one-shot timer for a main-actor owner. Replacing the deadline
/// does not enqueue a new sleeping task for every file change or popover open.
final class RefreshDeadline {
  private let timer = DispatchSource.makeTimerSource(queue: .main)

  @MainActor
  init(_ fire: @escaping @MainActor @Sendable () -> Void) {
    timer.setEventHandler { fire() }
    timer.activate()
  }

  deinit { timer.cancel() }

  @MainActor
  func schedule(after seconds: TimeInterval, tolerance: TimeInterval) {
    timer.schedule(deadline: .now() + seconds, leeway: .milliseconds(Int(tolerance * 1000)))
  }

  @MainActor
  func clear() { timer.schedule(deadline: .distantFuture) }
}
