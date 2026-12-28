import AVFAudio
import Foundation
import os

@MainActor
protocol FocusLoopPlaying: AnyObject {
  func play(
    url: URL, seamless: Bool, volume: Float,
    onFailure: @escaping @MainActor @Sendable () -> Void)
  func setVolume(_ volume: Float)
  func stop(immediate: Bool)
}

@MainActor
final class FocusLoopPlayer: FocusLoopPlaying {
  private let worker: FocusLoopWorker
  private var request: FocusLoopRequest?

  init(engineFactory: @escaping @Sendable () -> AVAudioEngine = { AVAudioEngine() }) {
    worker = FocusLoopWorker(engineFactory: engineFactory)
  }

  func play(
    url: URL, seamless: Bool, volume: Float,
    onFailure: @escaping @MainActor @Sendable () -> Void
  ) {
    request?.cancel()
    let next = FocusLoopRequest(url: url, seamless: seamless, onFailure: onFailure)
    request = next
    worker.enqueue { $0.play(next, volume: volume) }
  }

  func setVolume(_ volume: Float) {
    worker.enqueue { $0.setVolume(volume) }
  }

  func stop(immediate: Bool) {
    request?.cancel()
    request = nil
    worker.enqueue { $0.stop(immediate: immediate) }
  }

  deinit {
    request?.cancel()
    worker.enqueue { $0.stop(immediate: true) }
  }
}

/// A stop may arrive while Core Audio is still opening the output device.
/// Cancel synchronously so that a delayed start cannot make a sound.
private struct FocusLoopRequest: Sendable {
  let url: URL
  let seamless: Bool
  let onFailure: @MainActor @Sendable () -> Void
  private let cancelled = OSAllocatedUnfairLock(initialState: false)

  var isCancelled: Bool { cancelled.withLock { $0 } }

  func cancel() { cancelled.withLock { $0 = true } }

  func reportFailure() {
    Task { @MainActor in
      if !isCancelled { onFailure() }
    }
  }
}

/// All AVAudioEngine, file, and scheduling state lives on one serial queue.
/// System callbacks only forward a voice ID and buffer index to this queue.
private final class FocusLoopWorker: @unchecked Sendable {
  private let queue = DispatchQueue(label: "Pulse.FocusAudio", qos: .userInitiated)
  private let engineFactory: @Sendable () -> AVAudioEngine
  private var current: Voice?
  private var retiring: Voice?
  private var recovery: DispatchWorkItem?
  private var volume: Float = 0

  private final class Voice {
    let id = UUID()
    let engine: AVAudioEngine
    let node = AVAudioPlayerNode()
    let request: FocusLoopRequest
    let reader: FocusLoopReader
    let buffers: [AVAudioPCMBuffer]
    var rampID = 0
    var observer: NSObjectProtocol?

    init(request: FocusLoopRequest, engineFactory: () -> AVAudioEngine) throws {
      self.request = request
      let reader = try FocusLoopReader(url: request.url, seamless: request.seamless)
      self.reader = reader
      buffers = try (0..<(reader.fitsInBuffer ? 1 : 4)).map { _ in try reader.makeBuffer() }
      engine = engineFactory()
      let output = engine.outputNode.outputFormat(forBus: 0)
      guard output.channelCount > 0, output.sampleRate > 0 else {
        throw FocusLoopReader.Failure.unavailableOutput
      }
      engine.attach(node)
      engine.connect(node, to: engine.mainMixerNode, format: reader.format)
      node.volume = 0
    }

    func start() throws {
      try engine.start()
      guard engine.isRunning else { throw FocusLoopReader.Failure.unavailableOutput }
      guard !request.isCancelled else { throw CancellationError() }
      #if compiler(>=6.4)
        if #available(macOS 27, *) {
          try node.playAudio()
          return
        }
      #endif
      node.play()
    }

    func close() {
      if let observer { NotificationCenter.default.removeObserver(observer) }
      observer = nil
      node.stop()
      engine.stop()
    }
  }

  init(engineFactory: @escaping @Sendable () -> AVAudioEngine) {
    self.engineFactory = engineFactory
  }

  func enqueue(_ action: @escaping @Sendable (FocusLoopWorker) -> Void) {
    queue.async { action(self) }
  }

  func play(_ request: FocusLoopRequest, volume: Float) {
    recovery?.cancel()
    recovery = nil
    retiring?.close()
    retiring = nil
    self.volume = volume
    prepare(request, retries: 3)
  }

  private func prepare(_ request: FocusLoopRequest, retries: Int) {
    guard !request.isCancelled else { return }
    do {
      let voice = try Voice(request: request, engineFactory: engineFactory)
      guard !request.isCancelled else { return }
      let id = voice.id
      for index in voice.buffers.indices { schedule(voice, index: index) }
      voice.observer = NotificationCenter.default.addObserver(
        forName: .AVAudioEngineConfigurationChange, object: voice.engine, queue: nil
      ) { [weak self] _ in
        self?.enqueue { $0.configurationChanged(id) }
      }
      do {
        try voice.start()
      } catch {
        voice.close()
        throw FocusLoopReader.Failure.unavailableOutput
      }
      retireCurrent()
      current = voice
      ramp(voice, to: volume, duration: 0.3)
    } catch FocusLoopReader.Failure.unavailableOutput where retries > 0 {
      // During a route change the device may briefly have zero channels.
      retry(request, remaining: retries - 1)
    } catch {
      request.reportFailure()
    }
  }

  func setVolume(_ volume: Float) {
    self.volume = volume
    if let current { ramp(current, to: volume, duration: 0.04) }
  }

  func stop(immediate: Bool) {
    recovery?.cancel()
    recovery = nil
    if immediate {
      current?.close()
      retiring?.close()
      current = nil
      retiring = nil
    } else {
      retireCurrent()
    }
  }

  private func retireCurrent() {
    guard let current else { return }
    retiring?.close()
    retiring = current
    self.current = nil
    ramp(current, to: 0, duration: 0.2)
  }

  private func schedule(_ voice: Voice, index: Int) {
    let buffer = voice.buffers[index]
    if voice.reader.fitsInBuffer {
      voice.node.scheduleBuffer(buffer, at: nil, options: .loops)
      return
    }
    let id = voice.id
    voice.node.scheduleBuffer(buffer, completionCallbackType: .dataConsumed) { [weak self] _ in
      self?.enqueue { $0.refill(id, index: index) }
    }
  }

  private func refill(_ id: UUID, index: Int) {
    guard let voice = current, voice.id == id else { return }
    do {
      try voice.reader.fill(voice.buffers[index])
      schedule(voice, index: index)
    } catch {
      stop(immediate: true)
      voice.request.reportFailure()
    }
  }

  private func ramp(_ voice: Voice, to volume: Float, duration: TimeInterval) {
    let target = min(1, max(0, volume))
    voice.rampID += 1
    let token = voice.rampID
    let id = voice.id
    let start = DispatchTime.now().uptimeNanoseconds
    let from = voice.node.volume

    @Sendable func tick() {
      guard let voice = self.current?.id == id ? self.current : self.retiring,
        voice.id == id, voice.rampID == token
      else { return }
      let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
      let t = Float(min(1, elapsed / duration))
      voice.node.volume = from + (target - from) * t
      if t < 1 {
        self.queue.asyncAfter(deadline: .now() + .milliseconds(8), execute: tick)
      } else if self.retiring === voice {
        self.retiring = nil
        voice.close()
      }
    }
    tick()
  }

  private func configurationChanged(_ id: UUID) {
    guard let current, current.id == id, !current.request.isCancelled else { return }
    stop(immediate: true)
    retry(current.request, remaining: 3)
  }

  private func retry(_ request: FocusLoopRequest, remaining: Int) {
    guard !request.isCancelled else { return }
    recovery?.cancel()
    let work = DispatchWorkItem { [weak self] in
      self?.prepare(request, retries: remaining)
    }
    recovery = work
    let delay = 150 << (3 - remaining)
    queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: work)
  }
}
