import AVFAudio
import XCTest
import os

@testable import Pulse

final class FocusLoopTests: XCTestCase {
  private final class OfflineEngine: AVAudioEngine, @unchecked Sendable {
    let starts = OSAllocatedUnfairLock(initialState: 0)
    let rejectStart = OSAllocatedUnfairLock(initialState: false)

    override func start() throws {
      starts.withLock { $0 += 1 }
      guard isInManualRenderingMode, !rejectStart.withLock({ $0 }) else {
        throw FocusLoopReader.Failure.unavailableOutput
      }
      try super.start()
    }
  }

  func testPreparedLoopKeepsEveryFrameAndBothChannelsAcrossPartialTail() throws {
    let samples = (0..<30_123).map { Float($0 % 751) / 1024 }
    let url = try fixture(samples)
    let reader = try FocusLoopReader(url: url, seamless: true)
    XCTAssertFalse(reader.fitsInBuffer)
    XCTAssertEqual(reader.capacity, 12_000)
    let block = try reader.makeBuffer()
    for cycle in 0..<4 {
      var left: [Float] = []
      var right: [Float] = []
      for index in 0..<3 {
        if cycle != 0 || index != 0 { try reader.fill(block) }
        let planes = try XCTUnwrap(block.floatChannelData)
        let frames = Int(block.frameLength)
        XCTAssertEqual(frames, index == 2 ? 6123 : 12_000)
        left += UnsafeBufferPointer(start: planes[0], count: frames)
        right += UnsafeBufferPointer(start: planes[1], count: frames)
      }
      XCTAssertEqual(left, samples)
      XCTAssertEqual(right, samples.map { -$0 })
    }
  }

  func testCustomAudioBlendsDiscontinuousEndpointsAcrossTwoReads() throws {
    let url = try fixture((0..<30_000).map { $0 < 5000 ? 0.75 : -0.75 })
    let reader = try FocusLoopReader(url: url, seamless: false)
    let block = try reader.makeBuffer()
    var samples: [Float] = []
    for index in 0..<4 {
      if index > 0 { try reader.fill(block) }
      let planes = try XCTUnwrap(block.floatChannelData)
      let frames = Int(block.frameLength)
      let left = UnsafeBufferPointer(start: planes[0], count: frames)
      let right = UnsafeBufferPointer(start: planes[1], count: frames)
      XCTAssertTrue(zip(left, right).allSatisfy { $0 == -$1 })
      samples += left
    }
    // The 4,800-frame overlap reduces the period to 25,200 frames.
    XCTAssertEqual(samples[20_400], -0.75)
    XCTAssertEqual(samples[25_199], 0.75)
    XCTAssertEqual(samples[25_200], 0.75)
    for index in 20_400..<25_200 {
      let change = samples[index + 1] - samples[index]
      XCTAssertTrue((0...0.001).contains(change))
    }
  }

  func testShortClipFitsOneBufferAndConstantSignalHasNoGainBump() throws {
    for count in [1, 6, 8, 900, 12_000] {
      let url = try fixture(Array(repeating: 0.5, count: count))
      let reader = try FocusLoopReader(url: url, seamless: false)
      XCTAssertTrue(reader.fitsInBuffer)
      let buffer = try reader.makeBuffer()
      let frames = Int(buffer.frameLength)
      XCTAssertEqual(frames, count < 8 ? count : count - count / 4)
      let plane = try XCTUnwrap(buffer.floatChannelData?[0])
      XCTAssertTrue(UnsafeBufferPointer(start: plane, count: frames).allSatisfy { $0 == 0.5 })
    }
  }

  @MainActor
  func testOfflineEngineRendersRepeatedCyclesWithoutPausesAndStops() async throws {
    let engine = try offlineEngine()
    let player = FocusLoopPlayer(engineFactory: { engine })
    defer { player.stop(immediate: true) }
    let url = try fixture(Array(repeating: 0.5, count: 30_123))
    player.play(url: url, seamless: true, volume: 0.5) { XCTFail("Unexpected playback error") }
    try await waitUntil { self.isPlaying(engine, at: 0.5) }

    let block = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 1024))
    for index in 0..<128 {
      let status = try engine.renderOffline(1024, to: block)
      XCTAssertEqual(status, .success)
      XCTAssertEqual(block.frameLength, 1024)
      let planes = try XCTUnwrap(block.floatChannelData)
      let left = UnsafeBufferPointer(start: planes[0], count: 1024)
      let right = UnsafeBufferPointer(start: planes[1], count: 1024)
      XCTAssertTrue(left.allSatisfy { abs($0 - 0.25) < 0.0001 })
      XCTAssertTrue(right.allSatisfy { abs($0 + 0.25) < 0.0001 })
      // Rendering is faster than real time. Allow actual consumption callbacks
      // to refill the four queued buffers before advancing to another cycle.
      if index.isMultiple(of: 4) { try await Task.sleep(for: .milliseconds(2)) }
    }

    player.setVolume(0.1)
    try await waitUntil { self.isPlaying(engine, at: 0.1) }
    player.stop(immediate: false)
    try await waitUntil { !engine.isRunning }
  }

  @MainActor
  func testRouteChangeRecoversOnceAndCancellationInvalidatesPendingRetry() async throws {
    let first = try offlineEngine()
    let unavailable = try offlineEngine()
    unavailable.rejectStart.withLock { $0 = true }
    let second = try offlineEngine()
    let starts = OSAllocatedUnfairLock(initialState: 0)
    let player = FocusLoopPlayer {
      let count = starts.withLock {
        $0 += 1
        return $0
      }
      if count == 1 { return first }
      return count == 2 ? unavailable : second
    }
    defer { player.stop(immediate: true) }
    // Even a one-frame loop must recover without a busy read/seek cycle.
    let url = try fixture([0.25])
    player.play(url: url, seamless: false, volume: 0.3) { XCTFail("Unexpected playback error") }
    try await waitUntil { self.isPlaying(first, at: 0.3) }
    for _ in 0..<3 {
      NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: first)
    }
    try await waitUntil { !first.isRunning }
    player.setVolume(0.6)
    try await waitUntil { self.isPlaying(second, at: 0.6) }
    let block = try XCTUnwrap(
      AVAudioPCMBuffer(pcmFormat: second.manualRenderingFormat, frameCapacity: 1024))
    let status = try second.renderOffline(1024, to: block)
    XCTAssertEqual(status, .success)
    XCTAssertEqual(block.frameLength, 1024)
    let planes = try XCTUnwrap(block.floatChannelData)
    let left = UnsafeBufferPointer(start: planes[0], count: Int(block.frameLength))
    XCTAssertTrue(left.allSatisfy { abs($0 - 0.15) < 0.0001 })
    NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: second)
    try await waitUntil { !second.isRunning }
    player.stop(immediate: true)
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertEqual(starts.withLock { $0 }, 3)
    XCTAssertEqual(unavailable.starts.withLock { $0 }, 1)
    XCTAssertFalse(second.isRunning)
  }

  @MainActor
  func testStopDuringPreparationCannotResurrectAStaleVoice() async throws {
    let delayed = try offlineEngine()
    let replacement = try offlineEngine()
    let preparing = OSAllocatedUnfairLock(initialState: false)
    let release = DispatchSemaphore(value: 0)
    let player = FocusLoopPlayer {
      let first = preparing.withLock {
        let first = !$0
        $0 = true
        return first
      }
      if first {
        _ = release.wait(timeout: .now() + 2)
        return delayed
      }
      return replacement
    }
    defer { player.stop(immediate: true) }
    let url = try fixture(Array(repeating: 0.25, count: 5000))
    player.play(url: url, seamless: true, volume: 0.4) { XCTFail("Stale error") }
    try await waitUntil { preparing.withLock { $0 } }
    player.stop(immediate: false)
    player.play(url: url, seamless: true, volume: 0.8) { XCTFail("Replacement failed") }
    release.signal()
    try await waitUntil { self.isPlaying(replacement, at: 0.8) }
    XCTAssertFalse(delayed.isRunning)
    XCTAssertEqual(delayed.starts.withLock { $0 }, 0)
    XCTAssertEqual(replacement.starts.withLock { $0 }, 1)
  }

  @MainActor
  func testUnreadableSourceCannotStartOutputOrRetireExistingAudio() async throws {
    let engine = try offlineEngine()
    let player = FocusLoopPlayer(engineFactory: { engine })
    defer { player.stop(immediate: true) }
    let url = try fixture(Array(repeating: 0.5, count: 3000))
    player.play(url: url, seamless: true, volume: 0.5) { XCTFail("Unexpected playback error") }
    try await waitUntil { self.isPlaying(engine, at: 0.5) }
    var failures = 0
    player.play(url: url.appendingPathExtension("missing"), seamless: true, volume: 0.2) {
      failures += 1
    }
    try await waitUntil { failures == 1 }
    XCTAssertTrue(isPlaying(engine, at: 0.5))
  }

  private func fixture(_ samples: [Float]) throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".caf")
    addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    let file = try AVAudioFile(forWriting: url, settings: settings)
    let frames = AVAudioFrameCount(samples.count)
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
    buffer.frameLength = frames
    let planes = try XCTUnwrap(buffer.floatChannelData)
    for (index, value) in samples.enumerated() {
      planes[0][index] = value
      planes[1][index] = -value
    }
    try file.write(from: buffer)
    return url
  }

  private func offlineEngine() throws -> OfflineEngine {
    let engine = OfflineEngine()
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 1024)
    return engine
  }

  private func isPlaying(_ engine: AVAudioEngine, at volume: Float) -> Bool {
    guard engine.isRunning,
      let node = engine.attachedNodes.compactMap({ $0 as? AVAudioPlayerNode }).first
    else { return false }
    return node.isPlaying && abs(node.volume - volume) < 0.0001
  }

  @MainActor
  private func waitUntil(_ ready: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while !ready() {
      guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
      try await Task.sleep(for: .milliseconds(5))
    }
  }
}
