import Foundation

/// One session belongs to the application, even when its popover has closed.
/// Only explicit confirmation of a still-valid selection may start an engine.
@MainActor
final class ScreenRecordingController {
  enum Presentation { case show, hide, update }
  let model: RecordingPanelModel
  var present: (Presentation) -> Void = { _ in }
  var selectFolder: (URL) async -> URL? = { _ in nil }
  var showInFinder: (URL) -> Void = { _ in }

  private let defaults: UserDefaults
  private let picker: any RecordingPicking
  private let makeEngine: @MainActor () -> any RecordingEngine
  private var destination: RecordingDestination
  private var source: RecordingSource?
  private var generation: UInt64 = 0
  private var operation: Task<Void, Never>?
  private var engine: (any RecordingEngine)?
  private var output: RecordingOutput?
  private var pendingStop = false
  private var interruption: String?
  private var selectingFolder = false

  var isBusy: Bool {
    switch model.phase {
    case .preparing, .recording, .saving: true
    default: false
    }
  }

  init(
    defaults: UserDefaults, picker: any RecordingPicking,
    makeEngine: @escaping @MainActor () -> any RecordingEngine
  ) {
    self.defaults = defaults
    self.picker = picker
    self.makeEngine = makeEngine
    destination = RecordingDestination(defaults: defaults)
    model = RecordingPanelModel(directory: destination.directory)
    model.pick = { [weak self] in self?.pick($0) }
    model.start = { [weak self] in self?.start() }
    model.toggleAudio = { [weak self] in self?.toggleAudio() }
    model.chooseDirectory = { [weak self] in self?.chooseDirectory() }
    model.stop = { [weak self] in self?.stop() }
    model.cancel = { [weak self] in self?.dismiss() }
    model.retry = { [weak self] in self?.beginChoice() }
    model.reveal = { [weak self] in
      guard let self, let url = self.model.resultURL else { return }
      self.showInFinder(url)
    }
  }

  func open() {
    if model.phase == .idle {
      beginChoice()
    } else if model.phase == .picking {
      // Reopening the tool also lets the user back out of a pending system
      // permission prompt or a lost picker without starting another stream.
      operation?.cancel()
      operation = nil
      releaseSource()
      transition(.choosing, .show)
    } else {
      present(.show)
    }
  }

  private func transition(_ phase: RecordingPhase, _ presentation: Presentation) {
    model.phase = phase
    present(presentation)
  }

  private func beginChoice() {
    guard [.idle, .failed, .saved].contains(model.phase) else { return }
    model.message = nil
    model.resultURL = nil
    model.startedAt = nil
    // A failed attempt still belongs to the same recording. Retrying must
    // never silently re-enable audio the user already switched off.
    if model.phase != .failed { model.audioEnabled = true }
    interruption = nil
    pendingStop = false
    transition(.choosing, .show)
  }

  private func releaseSource() {
    generation &+= 1
    selectingFolder = false
    source = nil
    model.mode = nil
    model.sourceName = nil
    picker.cancel()
  }

  private func dismiss() {
    if model.phase == .preparing {
      stop()
      return
    }
    if isBusy {
      present(.hide)
      return
    }
    operation?.cancel()
    operation = nil
    releaseSource()
    model.resultURL = nil
    model.message = nil
    transition(.idle, .hide)
  }

  private func pick(_ mode: RecordingMode) {
    guard model.phase == .choosing, !selectingFolder else { return }
    releaseSource()
    let id = generation
    model.message = nil
    model.mode = mode
    transition(.picking, .hide)
    operation = Task { [weak self, picker] in
      do {
        try Task.checkCancellation()
        let selection = try await picker.pick(mode)
        guard let self, self.generation == id, self.model.phase == .picking else { return }
        self.operation = nil
        guard let selection else {
          self.releaseSource()
          self.transition(.choosing, .show)
          return
        }
        guard selection.mode == mode, selection.isValid() else {
          self.selectionLost()
          return
        }
        self.source = selection
        self.model.sourceName = selection.name
        self.transition(.choosing, .show)
      } catch {
        guard let self, self.generation == id else { return }
        self.operation = nil
        self.releaseSource()
        self.model.message = error is CancellationError ? nil : error.localizedDescription
        self.transition(error is CancellationError ? .choosing : .failed, .show)
      }
    }
  }

  private func chooseDirectory() {
    guard model.phase == .choosing, !selectingFolder else { return }
    let id = generation
    selectingFolder = true
    operation = Task { [weak self] in
      guard let self, !Task.isCancelled, self.generation == id else { return }
      let url = await self.selectFolder(self.destination.directory)
      guard self.generation == id else { return }
      self.selectingFolder = false
      self.operation = nil
      guard let url, url.isFileURL else { return }
      self.destination = RecordingDestination(directory: url)
      self.defaults.set(url, forKey: RecordingDestination.preference)
      self.model.directory = url
      self.model.message = nil
    }
  }

  private func toggleAudio() {
    let phase = model.phase
    guard phase == .choosing || phase == .recording else { return }
    let enabled = !model.audioEnabled
    engine?.setAudioEnabled(enabled)
    // A lost capture clock can synchronously interrupt the session.
    guard model.phase == phase else { return }
    model.audioEnabled = enabled
    present(.update)
  }

  private func start() {
    guard model.phase == .choosing, !selectingFolder, let source else { return }
    guard source.isValid() else {
      selectionLost()
      return
    }
    let id = generation
    model.message = nil
    pendingStop = false
    interruption = nil
    transition(.preparing, .hide)
    operation = Task { [self, destination] in
      do {
        try Task.checkCancellation()
        let file = try await Task.detached(priority: .userInitiated) {
          try destination.prepare()
        }.value
        output = file
        try Task.checkCancellation()
        guard source.isValid() else { throw RecordingFileError.interrupted }
        let recorder = makeEngine()
        engine = recorder
        try await recorder.start(
          source: source, output: file.temporary, audioEnabled: model.audioEnabled
        ) { [weak self] reason in
          guard let self, self.generation == id else { return }
          self.stop(reason: reason, cancelStartup: false)
        }
        operation = nil
        model.startedAt = .now
        if pendingStop || Task.isCancelled {
          finishRecording()
        } else {
          transition(.recording, .hide)
        }
      } catch {
        if output == nil, !Task.isCancelled {
          operation = nil
          model.message = PulseLocalization.string(
            "Cannot save here. Choose another recording folder and try again.")
          transition(.choosing, .show)
        } else {
          await fail(Task.isCancelled && output == nil ? CancellationError() : error)
        }
      }
    }
  }

  /// A display disappearing must not widen an authorized region.
  func validateSelection() {
    guard let source, !source.isValid() else { return }
    selectionLost()
  }

  private func selectionLost() {
    let reason = PulseLocalization.string("Select a valid screen, window, or area again.")
    if isBusy {
      stop(reason: reason)
    } else {
      releaseSource()
      model.message = reason
      transition(.choosing, .show)
    }
  }

  func suspend() {
    if isBusy {
      stop(
        reason: PulseLocalization.string("Recording stopped when the Mac locked or went to sleep."))
    } else if model.phase == .choosing || model.phase == .picking {
      dismiss()
    }
  }

  func stop(reason: String? = nil, cancelStartup: Bool = true) {
    guard model.phase == .preparing || model.phase == .recording else { return }
    if interruption == nil { interruption = reason }
    if model.phase == .preparing {
      pendingStop = true
      if cancelStartup { operation?.cancel() }
      return
    }
    finishRecording()
  }

  private func finishRecording() {
    guard let engine, let output else { return }
    transition(.saving, .update)
    operation = Task { [self] in
      do {
        try await engine.stop()
        let result = try await Task.detached(priority: .userInitiated) {
          try output.publish()
        }.value
        cleanup()
        model.resultURL = result
        model.message = interruption
        transition(.saved, .show)
      } catch {
        await fail(error)
      }
    }
  }

  private func cleanup() {
    engine = nil
    output = nil
    operation = nil
    releaseSource()
    model.startedAt = nil
  }

  private func fail(_ error: Error) async {
    let recovered = await Task.detached(priority: .utility) { [output] in
      output?.recoverAfterFailure()
    }.value
    cleanup()
    if error is CancellationError, interruption == nil, recovered == nil {
      transition(.idle, .hide)
      return
    }
    model.resultURL = recovered
    if recovered != nil {
      model.message = PulseLocalization.string(
        "The recording could not be saved. A temporary file is available in Finder.")
    } else if let interruption {
      model.message = interruption
    } else if let fileError = error as? RecordingFileError {
      model.message = PulseLocalization.string(
        fileError == .interrupted
          ? "Select a valid screen, window, or area again."
          : "Could not write the video. Check the folder and available disk space.")
    } else {
      model.message = error.localizedDescription
    }
    transition(.failed, .show)
  }

  /// Preparation can hand off to a separate finalization task. Bound the wait
  /// for a stalled external disk without cancelling the only copy of a movie.
  func finishForExit(timeout: Duration = .seconds(25)) async -> Bool {
    guard isBusy else { return true }
    stop()
    let deadline = ContinuousClock.now + timeout
    while isBusy {
      guard !Task.isCancelled, .now < deadline else { return false }
      try? await Task.sleep(for: .milliseconds(50))
    }
    return model.phase == .saved || model.phase == .idle
  }
}
