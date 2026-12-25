import Foundation
import UserNotifications

enum ResourceAlert: Hashable {
  case cpu, memory

  static let identifier = "pulse-resource-monitor"

  @MainActor
  func deliver() {
    let content = UNMutableNotificationContent()
    content.title = "Pulse · " + PulseLocalization.string("Resource Monitor")
    content.body = PulseLocalization.string(
      self == .cpu
        ? "System CPU has exceeded 90% for a minute. View the busiest processes."
        : "Memory pressure has been critical for a minute. View memory usage.")
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil))
  }
}

struct ResourceAlertPolicy {
  private var began: [ResourceAlert: UInt64] = [:]
  private var last: [ResourceAlert: UInt64] = [:]

  mutating func resetDuration() { began.removeAll() }

  mutating func update(_ frame: ResourceFrame) -> ResourceAlert? {
    if frame.gap { resetDuration() }
    var notice: ResourceAlert?
    for (kind, active) in [
      (ResourceAlert.memory, frame.pressure == .critical),
      (.cpu, (frame.usage.cpu ?? 0) > 90),
    ] {
      guard active else {
        began[kind] = nil
        continue
      }
      if began[kind] == nil { began[kind] = frame.id }
      guard let start = began[kind], frame.id >= start + 60_000,
        last[kind].map({ frame.id >= $0 + 900_000 }) ?? true
      else { continue }
      last[kind] = frame.id
      notice = notice ?? kind
    }
    return notice
  }
}
