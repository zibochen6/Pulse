import AppKit

struct ClientExit: Sendable {
  let pid: pid_t
  let when: Date
  let url: URL
  func crashed() async -> Bool {
    let reports = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Logs/DiagnosticReports")
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: reports, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    for f in files where f.lastPathComponent.hasPrefix("龙猫云-官方版") && f.pathExtension == "ips" {
      guard
        let date = try? f.resourceValues(forKeys: [.contentModificationDateKey])
          .contentModificationDate,
        abs(date.timeIntervalSince(when)) < 65,
        let bytes = try? Data(contentsOf: f, options: .mappedIfSafe),
        bytes.count < 12_000_000, let pos = bytes.firstIndex(of: 10),
        let header = (try? JSONSerialization.jsonObject(with: bytes.prefix(upTo: pos)))
          as? [String: Any],
        header["bundleID"] as? String == RouteMonitor.longmao,
        let body = (try? JSONSerialization.jsonObject(with: bytes.suffix(from: pos + 1)))
          as? [String: Any],
        body["pid"] as? Int32 == pid, let ex = body["exception"] as? [String: Any],
        let signal = ex["signal"] as? String
      else { continue }
      if Self.crashSignals.contains(signal) { return true }
    }
    return false
  }
  static let crashSignals = ["SIGSEGV", "SIGABRT", "SIGBUS", "SIGILL", "SIGTRAP", "SIGFPE"]
  @MainActor func restore() {
    let defaults = UserDefaults.standard
    let now = Date().timeIntervalSince1970
    guard now - defaults.double(forKey: "routeLastRecovery") >= 1800,
      url.path == "/Applications/龙猫云-官方版.app",
      Bundle(url: url)?.bundleIdentifier == RouteMonitor.longmao,
      NSRunningApplication.runningApplications(withBundleIdentifier: RouteMonitor.longmao).isEmpty,
      NSRunningApplication.runningApplications(withBundleIdentifier: ClashController.bundle)
        .isEmpty,
      let prefs = RouteMonitor.preferences()?["appSetting"] as? ProxyMap,
      prefs["autoRun"] as? Bool == true, prefs["silentLaunch"] as? Bool == true,
      [NetworkRoute.direct, RouteMonitor.localProxy].contains(NetworkRoute.current())
    else { return }
    defaults.set(now, forKey: "routeLastRecovery")
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.hides = true
    config.addsToRecentItems = false
    config.promptsUserIfNeeded = false
    NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
  }
}
