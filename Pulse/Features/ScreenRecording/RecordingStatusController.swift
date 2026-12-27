import AppKit
import Combine

extension RecordingPanelModel {
  var audioSymbol: String { audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill" }

  var audioAction: String {
    PulseLocalization.string(
      audioEnabled ? "Mute system audio in recording" : "Record system audio")
  }

  var stopAction: String {
    PulseLocalization.string("Stop Recording") + (stopShortcut.map { "  " + $0 } ?? "")
  }
}

/// Allows exercising the same targets and lifecycle with offscreen buttons.
@MainActor
protocol RecordingStatusItem: AnyObject {
  var control: NSButton? { get }
  func remove()
}

extension NSStatusItem: RecordingStatusItem {
  var control: NSButton? { button }
  func remove() { NSStatusBar.system.removeStatusItem(self) }
}

/// Transient controls have their own targets. They never replace the usage item
/// or send clock updates through the recording model or the home view.
@MainActor
final class RecordingStatusController: NSObject {
  private let model: RecordingPanelModel
  private let makeItem: (CGFloat) -> any RecordingStatusItem
  private var stopItem: (any RecordingStatusItem)?
  private var audioItem: (any RecordingStatusItem)?
  private var ticker: AnyCancellable?

  init(
    model: RecordingPanelModel,
    makeItem: @escaping (CGFloat) -> any RecordingStatusItem = {
      NSStatusBar.system.statusItem(withLength: $0)
    }
  ) {
    self.model = model
    self.makeItem = makeItem
  }

  func update() {
    let recording = model.phase == .recording
    if !recording {
      ticker = nil
      audioItem?.remove()
      audioItem = nil
      if model.phase != .saving {
        stopItem?.remove()
        stopItem = nil
        return
      }
    }
    if stopItem == nil {
      stopItem = makeItem(NSStatusItem.variableLength)
    }
    if let stop = stopItem?.control {
      let title = recording ? model.stopAction : PulseLocalization.string("Saving…")
      stop.target = self
      stop.action = #selector(stopRecording)
      stop.isEnabled = recording
      stop.image = NSImage(
        systemSymbolName: recording ? "stop.circle.fill" : "hourglass",
        accessibilityDescription: nil)
      stop.imagePosition = .imageLeading
      stop.font =
        recording
        ? .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        : .menuBarFont(ofSize: 0)
      stop.contentTintColor = recording ? .systemRed : nil
      stop.toolTip = title
      stop.setAccessibilityLabel(title)
      if !recording {
        stop.title = " " + title
        stop.setAccessibilityValue(nil)
        return
      }
    }
    guard recording else { return }
    if audioItem == nil {
      audioItem = makeItem(NSStatusItem.squareLength)
    }
    if let audio = audioItem?.control {
      audio.target = self
      audio.action = #selector(toggleAudio)
      audio.image = NSImage(systemSymbolName: model.audioSymbol, accessibilityDescription: nil)
      audio.toolTip = model.audioAction
      audio.setAccessibilityLabel(model.audioAction)
    }
    updateElapsed()
    if ticker == nil {
      ticker = Timer.publish(every: 1, tolerance: 0.1, on: .main, in: .common)
        .autoconnect().sink { [weak self] _ in self?.updateElapsed() }
    }
  }

  private func updateElapsed() {
    guard model.phase == .recording, let stop = stopItem?.control else { return }
    let elapsed = Self.elapsed(since: model.startedAt, now: Date())
    stop.title = " " + elapsed
    stop.setAccessibilityValue(elapsed)
  }

  static func elapsed(since start: Date?, now: Date) -> String {
    let seconds = max(0, Int(now.timeIntervalSince(start ?? now)))
    if seconds < 3600 {
      return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
    return String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
  }

  @objc private func stopRecording() {
    guard model.phase == .recording else { return }
    model.stop()
  }

  @objc private func toggleAudio() {
    guard model.phase == .recording else { return }
    model.toggleAudio()
  }
}
