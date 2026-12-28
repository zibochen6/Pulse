import AppKit

enum FocusChime: String, CaseIterable, Sendable {
  case glass = "Glass"
  case tink = "Tink"
  case ping = "Ping"
  case bottle = "Bottle"
  case pop = "Pop"

  @MainActor static let available: [FocusChime] = {
    guard PulseRuntimeServices().permitsLiveAccess else { return allCases }
    return allCases.filter { $0 == .glass || NSSound(named: $0.rawValue) != nil }
  }()
}

@MainActor
protocol FocusChimePlaying: AnyObject {
  /// A successful start returns the expected duration for the idle-install guard.
  func play(_ chime: FocusChime) -> TimeInterval?
  func beep()
  func stop()
}

@MainActor
final class FocusChimePlayer: FocusChimePlaying {
  private var playing: NSSound?

  func play(_ chime: FocusChime) -> TimeInterval? {
    guard let sound = NSSound(named: chime.rawValue), sound.play() else { return nil }
    playing = sound
    return sound.duration
  }

  func beep() {
    NSSound.beep()
  }

  func stop() {
    playing?.stop()
    playing = nil
  }
}
