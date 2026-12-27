import CoreMedia
import ScreenCaptureKit
import os

private let recordingLog = Logger(
  subsystem: Bundle.main.bundleIdentifier ?? "Pulse", category: "ScreenRecording")

@MainActor
final class ScreenRecordingEngine: RecordingEngine {
  private var stream: SCStream?
  private var captureClock: CMClock?
  private var sink: RecordingSink?
  private var windowExists: (@MainActor () -> Bool)?
  private var windowCheck: Task<Void, Never>?
  private var interruption: (@MainActor @Sendable (String?) -> Void)?
  private var startup: CheckedContinuation<Void, Error>?
  private var finalization: CheckedContinuation<Void, Error>?
  private var stopRequested = false

  static func configuration(mode: RecordingMode, pixels: CGSize, crop: CGRect?) throws
    -> SCStreamConfiguration
  {
    guard pixels.width.isFinite, pixels.height.isFinite, pixels.width >= 16, pixels.height >= 16
    else { throw RecordingFailure.source }
    let landscape = pixels.width >= pixels.height
    let scale = min(
      1, (landscape ? 3840 : 2160) / pixels.width, (landscape ? 2160 : 3840) / pixels.height)
    let config = SCStreamConfiguration()
    config.width = Int(pixels.width * scale / 2) * 2
    config.height = Int(pixels.height * scale / 2) * 2
    guard config.width >= 16, config.height >= 16 else { throw RecordingFailure.source }
    if mode == .region {
      guard let crop, !crop.isEmpty, crop.minX >= 0, crop.minY >= 0,
        crop.maxX.isFinite, crop.maxY.isFinite
      else { throw RecordingFailure.source }
      config.sourceRect = crop
    } else if crop != nil {
      throw RecordingFailure.source
    }
    config.scalesToFit = false
    config.showsCursor = true
    if #available(macOS 14, *) {
      config.preservesAspectRatio = true
      config.ignoreShadowsSingleWindow = mode == .window
    }
    config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    config.colorSpaceName = CGColorSpace.itur_709
    config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
    config.queueDepth = 3
    config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
    // System sound stays on this clock, even if the user starts muted.
    config.capturesAudio = true
    config.channelCount = 2
    config.sampleRate = 48_000
    config.excludesCurrentProcessAudio = true
    if #available(macOS 15, *) { config.captureMicrophone = false }
    return config
  }

  func start(
    source: RecordingSource, output: URL, audioEnabled: Bool,
    onInterruption: @escaping @MainActor @Sendable (String?) -> Void
  ) async throws {
    try Task.checkCancellation()
    guard !stopRequested, stream == nil, source.isValid() else { throw RecordingFailure.source }
    #if compiler(>=6.4)
      if #available(macOS 27, *), source.filter.isMicrophoneEnabled {
        throw RecordingFailure.source
      }
    #endif
    let config = try Self.configuration(
      mode: source.mode, pixels: source.pixelSize, crop: source.sourceRect)
    let sink = RecordingSink(
      output: output, size: CGSize(width: config.width, height: config.height),
      audioEnabled: audioEnabled
    ) { [weak self] event in
      Task { @MainActor in self?.handle(event) }
    }
    let stream = SCStream(filter: source.filter, configuration: config, delegate: sink)
    try stream.addStreamOutput(sink, type: .screen, sampleHandlerQueue: sink.queue)
    do {
      try stream.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue)
    } catch {
      throw RecordingFailure.audio
    }
    self.stream = stream
    self.sink = sink
    windowExists = source.mode == .window ? source.isValid : nil
    interruption = onInterruption

    let began = DispatchTime.now().uptimeNanoseconds
    let timeout = Task { [weak self] in
      try await Task.sleep(for: .seconds(8))
      self?.completeStartup(.failure(RecordingFailure.noFrame))
    }
    defer { timeout.cancel() }
    do {
      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          startup = continuation
          stream.startCapture { error in
            if let error { sink.reportStreamError(error) }
          }
        }
      } onCancel: { [weak self] in
        Task { @MainActor in self?.completeStartup(.failure(CancellationError())) }
      }
      captureClock = stream.synchronizationClock
      let elapsed = (DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
      recordingLog.debug("First video frame accepted in \(elapsed, privacy: .public) ms")
      if #unavailable(macOS 14), source.mode == .window {
        // Ventura has no inactive delegate notification, but our picker knows
        // the owner's PID and window ID. Never enumerate other windows here.
        windowCheck = Task { [weak self] in
          while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.interruption != nil else { return }
            self.handle(.inactive)
          }
        }
      }
    } catch {
      interruption = nil
      requestCaptureStop()
      await sink.discard()
      releaseCapture()
      throw error
    }
  }

  private func handle(_ event: RecordingSink.Event) {
    guard let interruption else { return }
    let failure: RecordingFailure?
    switch event {
    case .started:
      completeStartup(.success(()))
      return
    case .inactive:
      // A minimized window may become active again. Check its identity, not
      // visibility, and never infer closure from a static picture.
      guard let windowExists, !windowExists() else { return }
      failure = .windowClosed
    case .ended:
      // A terminal status can precede didStopWithError. Give its more
      // specific reason (including a user-initiated stop) precedence.
      Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(150))
        guard let self, self.interruption != nil else { return }
        self.handle(.stopped(self.windowExists?() == false ? .windowClosed : .interrupted))
      }
      return
    case .stopped(let reason):
      failure = reason
    }
    self.interruption = nil
    if startup != nil {
      completeStartup(.failure(failure ?? RecordingFailure.interrupted))
    } else {
      interruption(failure?.errorDescription)
    }
  }

  private func completeStartup(_ result: Result<Void, Error>) {
    startup?.resume(with: result)
    startup = nil
  }

  func setAudioEnabled(_ enabled: Bool) {
    guard let stream, let sink, interruption != nil else { return }
    let time = (captureClock ?? stream.synchronizationClock).map(CMClockGetTime) ?? .invalid
    do {
      try sink.mute.setEnabled(enabled, at: time)
    } catch {
      handle(.stopped(.audio))
    }
  }

  func stop() async throws {
    guard let stream, let sink, startup == nil, finalization == nil else {
      throw RecordingFailure.interrupted
    }
    interruption = nil
    let end = CMClockGetTime(
      captureClock ?? stream.synchronizationClock ?? CMClockGetHostTimeClock())
    try? sink.mute.setEnabled(false, at: end)
    // Commit everything already on the serial callback queue. Do not depend
    // on a second stop callback from a stream that macOS has already stopped.
    requestCaptureStop()
    let timeout = Task { [weak self] in
      try await Task.sleep(for: .seconds(20))
      self?.completeFinalization(.failure(RecordingFailure.write))
    }
    defer {
      timeout.cancel()
      releaseCapture()
    }
    try await withCheckedThrowingContinuation { continuation in
      finalization = continuation
      sink.finish(at: end) { [weak self] result in
        Task { @MainActor in self?.completeFinalization(result) }
      }
    }
  }

  private func completeFinalization(_ result: Result<Void, Error>) {
    finalization?.resume(with: result)
    finalization = nil
  }

  private func requestCaptureStop() {
    guard !stopRequested, let stream else { return }
    stopRequested = true
    windowCheck?.cancel()
    windowCheck = nil
    let began = DispatchTime.now().uptimeNanoseconds
    stream.stopCapture { _ in
      let elapsed = (DispatchTime.now().uptimeNanoseconds - began) / 1_000_000
      recordingLog.debug("Capture stop callback in \(elapsed, privacy: .public) ms")
    }
  }

  private func releaseCapture() {
    if let stream, let sink {
      try? stream.removeStreamOutput(sink, type: .screen)
      try? stream.removeStreamOutput(sink, type: .audio)
    }
    sink = nil
    stream = nil
    captureClock = nil
    windowExists = nil
  }
}

/// The stream dispatches both types directly to the same serial queue. Only
/// that queue touches the writer or accepts samples. The delegate can be called
/// on other queues and sends immutable events to the main actor.
private final class RecordingSink: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
  enum Event: Sendable {
    case started, inactive, ended
    case stopped(RecordingFailure?)
  }

  let queue = DispatchQueue(
    label: "Pulse.ScreenRecording", qos: .userInitiated, autoreleaseFrequency: .workItem)
  let mute: RecordingAudio
  private let output: URL
  private let size: CGSize
  private let event: @Sendable (Event) -> Void
  private var writer: RecordingWriter?
  private var accepting = true

  init(output: URL, size: CGSize, audioEnabled: Bool, event: @escaping @Sendable (Event) -> Void) {
    self.output = output
    self.size = size
    mute = RecordingAudio(enabled: audioEnabled)
    self.event = event
  }

  func stream(
    _ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType
  ) {
    guard accepting, sample.isValid else { return }
    do {
      if type == .screen {
        guard
          let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: false)
            as? [[SCStreamFrameInfo: Any]],
          let raw = attachments.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { return }
        if status == .stopped {
          accepting = false
          event(.ended)
          return
        }
        guard status == .complete || status == .started, sample.imageBuffer != nil,
          sample.dataReadiness == .ready
        else { return }
        if writer == nil { writer = try RecordingWriter(url: output, size: size, mute: mute) }
        if try writer?.appendVideo(sample) == true { event(.started) }
      } else if type == .audio, sample.dataReadiness == .ready {
        try writer?.appendAudio(sample)
      }
    } catch {
      accepting = false
      event(.stopped(error as? RecordingFailure ?? .write))
    }
  }

  func streamDidBecomeInactive(_ stream: SCStream) { event(.inactive) }

  func stream(_ stream: SCStream, didStopWithError error: Error) { reportStreamError(error) }

  func reportStreamError(_ error: Error) {
    switch (error as? SCStreamError)?.code {
    case .userStopped: event(.stopped(nil))
    case .failedToStartAudioCapture, .failedToStopAudioCapture: event(.stopped(.audio))
    default: event(.stopped(.interrupted))
    }
  }

  func discard() async {
    await withCheckedContinuation { continuation in
      queue.async { [self] in
        accepting = false
        writer?.cancel()
        writer = nil
        continuation.resume()
      }
    }
  }

  func finish(
    at end: CMTime, retries: Int = 50, completion: @escaping @Sendable (Result<Void, Error>) -> Void
  ) {
    queue.async { [self] in
      accepting = false
      do {
        guard let writer else { throw RecordingFailure.write }
        if writer.waitingForVideo && retries > 0 {
          queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
            finish(at: end, retries: retries - 1, completion: completion)
          }
          return
        }
        let submitted = writer.submittedFrames
        let dropped = writer.droppedFrames
        recordingLog.debug(
          "Video frames submitted \(submitted, privacy: .public), dropped \(dropped, privacy: .public)"
        )
        try writer.finish(at: end) { [weak self] in
          guard let self else { return }
          queue.async { [self] in
            guard self.writer?.completed == true else {
              completion(.failure(RecordingFailure.write))
              return
            }
            self.writer = nil
            Task { [output] in
              do {
                try await RecordingWriter.verify(output)
                completion(.success(()))
              } catch {
                completion(.failure(RecordingFailure.verification))
              }
            }
          }
        }
      } catch {
        completion(.failure(RecordingFailure.write))
      }
    }
  }
}
