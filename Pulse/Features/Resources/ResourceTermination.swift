import AppKit

enum ResourceTermination {
  private static let protected = "Protected process"
  private static let unverifiable = "Process identity could not be verified."
  private static let denied = "Permission denied."
  private static let refused = "The quit request could not be sent."

  static func restriction(_ target: ResourceProcess) -> String? {
    let id = target.id
    guard id.pid > 1, id.uid != 0, id.uid == getuid(), id.pid != getpid(),
      target.app?.id.pid != getpid()
    else { return protected }
    guard id.start != 0, target.path.hasPrefix("/") else { return unverifiable }

    // Protect OS services even when they run inside the user's login session.
    if target.path.hasPrefix("/System/") && !target.path.hasPrefix("/System/Applications/") {
      return protected
    }
    if target.path.hasPrefix("/usr/libexec/") || target.path.hasPrefix("/usr/sbin/")
      || target.path.hasPrefix("/sbin/") || target.path.hasPrefix("/Library/Apple/")
      || target.path == "/usr/bin/login" || target.path == "/usr/bin/nettop"
      || target.path == "/usr/bin/script"
      || target.path.hasPrefix(Bundle.main.bundlePath + "/")
    {
      return protected
    }
    return nil
  }

  static func hasExited(_ target: ResourceProcess) -> Bool {
    pr_has_exited(target.id.pid, target.id.start)
  }

  @MainActor
  static func request(_ target: ResourceProcess, force: Bool) -> String? {
    if let reason = restriction(target) { return reason }
    if target.isApp {
      // NSRunningApplication is bound to an instance. Acquire it before the last
      // identity check so that it cannot refer to a replacement after that check.
      guard let app = NSRunningApplication(processIdentifier: target.id.pid),
        app.bundleIdentifier == target.app?.bundleID,
        let path = app.executableURL?.path, ResourceNative.sameExecutable(path, target.path),
        !app.isTerminated,
        ResourceNative.matches(target)
      else { return unverifiable }
      let sent = force ? app.forceTerminate() : app.terminate()
      return sent ? nil : refused
    }
    switch pr_signal(target.id.pid, target.id.start, target.path, force) {
    case 0: return nil
    case ESRCH: return unverifiable
    case EACCES, EPERM: return denied
    default: return refused
    }
  }
}
