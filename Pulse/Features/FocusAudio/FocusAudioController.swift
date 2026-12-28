import Combine
import Foundation

@MainActor
final class FocusAudioController: ObservableObject {
  private enum Issue { case noDefault, unreadable, save, playback }

  @Published private(set) var customName: String?
  @Published private(set) var hasDefault: Bool
  @Published private(set) var isImporting = false
  @Published private var issue: Issue?

  var errorMessage: String? {
    switch issue {
    case .noDefault:
      PulseLocalization.string("The default rain sound is unavailable. Choose a local audio file.")
    case .unreadable:
      PulseLocalization.string("This audio file can’t be played. Choose another file.")
    case .save:
      PulseLocalization.string("Couldn’t save the audio. Check available space and try again.")
    case .playback:
      PulseLocalization.string(
        "Couldn’t play the background audio. Check your output device or choose another file.")
    case nil:
      nil
    }
  }

  var onIdle: (() -> Void)?
  var hasPendingWrite: Bool { isImporting }
  var blocksAutomaticInstall: Bool { isImporting || releaseTask != nil || pendingWakeChime }

  private let config: AppConfig
  private let store: FocusAudioStore?
  private let player: (any FocusLoopPlaying)?
  private let chimePlayer: (any FocusChimePlaying)?
  private var source: FocusAudioSource?
  private var volume: Float
  private var volumeObservation: AnyCancellable?
  private var importTask: Task<FocusAudioStore.Selection?, Error>?
  private var releaseTask: Task<Void, Never>?
  private var running = false
  private var sleeping = false
  private var terminated = false
  private var canComplete = false
  private var pendingWakeChime = false
  private var previewing = false
  private var activePlayback: UUID?

  convenience init(config: AppConfig, live: Bool) {
    guard live, PulseRuntimeServices().permitsLiveAccess else {
      self.init(config: config, store: nil)
      return
    }
    let directory = URL.applicationSupportDirectory.appending(
      path: "Pulse/FocusAudio", directoryHint: .isDirectory)
    self.init(
      config: config, store: FocusAudioStore(directory: directory),
      player: FocusLoopPlayer(), chimePlayer: FocusChimePlayer())
  }

  init(
    config: AppConfig, store: FocusAudioStore?, player: (any FocusLoopPlaying)? = nil,
    chimePlayer: (any FocusChimePlaying)? = nil
  ) {
    self.config = config
    self.store = store
    self.player = player
    self.chimePlayer = chimePlayer
    volume = Float(config.focusVolumePercent) / 100
    hasDefault = store?.hasDefault == true
    if let store {
      let selection = store.selected
      source = FocusAudioSource(store: store, selection: selection)
      customName = selection?.name
    }
    volumeObservation = config.$focusVolumePercent.dropFirst().sink { [weak self] percent in
      self?.adjustVolume(Float(percent) / 100)
    }
  }

  func setRunning(_ running: Bool) {
    guard !terminated, self.running != running else { return }
    self.running = running
    if running {
      canComplete = true
      pendingWakeChime = false
      stopChime()
      startBackground()
    } else if activePlayback != nil {
      stopBackground(immediate: false)
      holdAutomaticInstall(for: 0.5)
    }
  }

  /// Only the timer's onCompletion callback reaches this method. A falling
  /// isRunning edge also happens on cancellation and must never play a cue.
  func completed() {
    guard !terminated, !running, canComplete else { return }
    canComplete = false
    if sleeping {
      pendingWakeChime = true
    } else {
      playCompletion()
    }
  }

  func sleep() {
    guard !terminated, !sleeping else { return }
    sleeping = true
    stopBackground(immediate: true)
    stopChime()
  }

  func wake() {
    guard !terminated, sleeping else { return }
    sleeping = false
    if pendingWakeChime {
      pendingWakeChime = false
      playCompletion()
    } else {
      startBackground()
    }
  }

  func shutdown() {
    terminated = true
    pendingWakeChime = false
    volumeObservation = nil
    cancelImport()
    stopBackground(immediate: true)
    stopChime()
  }

  func importAudio(_ url: URL) {
    changeSource { try $0.importAudio(url) }
  }

  func restoreDefault() {
    changeSource {
      try $0.restoreDefault()
      return nil
    }
  }

  func cancelImport() { importTask?.cancel() }

  func clearError() { issue = nil }

  private func changeSource(
    _ operation: @escaping @Sendable (FocusAudioStore) throws -> FocusAudioStore.Selection?
  ) {
    // One writer owns the selection until the atomic commit or cleanup returns.
    guard let store, !terminated, !isImporting else { return }
    isImporting = true
    clearError()
    let job = Task.detached(priority: .userInitiated) { try operation(store) }
    importTask = job
    Task { [weak self] in
      let result = await job.result
      guard let self else { return }
      defer {
        importTask = nil
        isImporting = false
        if !terminated { onIdle?() }
      }
      guard !terminated else { return }
      hasDefault = store.hasDefault
      switch result {
      case .success(let selected):
        source?.retire()
        source = FocusAudioSource(store: store, selection: selected)
        customName = selected?.name
        startBackground()
      case .failure(is CancellationError):
        break
      case .failure(FocusAudioStore.Failure.noDefault):
        issue = .noDefault
      case .failure(FocusAudioStore.Failure.unreadable):
        issue = .unreadable
      case .failure:
        issue = .save
      }
    }
  }

  private func startBackground() {
    guard running, !sleeping, !terminated, volume > 0, let player, let source,
      source.selection != nil || hasDefault
    else { return }
    if issue == .playback { clearError() }
    let token = UUID()
    activePlayback = token
    player.play(url: source.url, seamless: source.selection == nil, volume: volume) {
      [weak self, source] in
      guard let self, self.activePlayback == token, self.source === source else { return }
      self.stopBackground(immediate: false)
      self.issue = .playback
    }
  }

  private func stopBackground(immediate: Bool) {
    activePlayback = nil
    player?.stop(immediate: immediate)
  }

  private func adjustVolume(_ value: Float) {
    volume = value
    if activePlayback == nil {
      startBackground()
    } else if value == 0 {
      stopBackground(immediate: false)
    } else {
      player?.setVolume(value)
    }
  }

  func preview() {
    guard !terminated, !sleeping, releaseTask == nil, let chimePlayer else { return }
    stopPreview()
    previewing = true
    _ = playChime(chimePlayer)
  }

  func stopPreview() {
    if previewing {
      chimePlayer?.stop()
      previewing = false
    }
  }

  private func stopChime() {
    releaseTask?.cancel()
    releaseTask = nil
    chimePlayer?.stop()
    previewing = false
  }

  private func playCompletion() {
    guard let chimePlayer else { return }
    stopPreview()
    let duration = playChime(chimePlayer)
    holdAutomaticInstall(for: min(4, max(0.5, duration + 0.2)))
  }

  private func playChime(_ player: any FocusChimePlaying) -> TimeInterval {
    let selection = config.focusChime
    if let duration = player.play(selection) { return duration }
    if selection != .glass, let duration = player.play(.glass) { return duration }
    player.beep()
    return 1
  }

  private func holdAutomaticInstall(for seconds: TimeInterval) {
    releaseTask?.cancel()
    releaseTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(seconds))
      guard !Task.isCancelled, let self else { return }
      releaseTask = nil
      onIdle?()
    }
  }
}
