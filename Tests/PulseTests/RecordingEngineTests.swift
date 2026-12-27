import AVFoundation
import ScreenCaptureKit
import VideoToolbox
import XCTest

@testable import Pulse

final class RecordingEngineTests: XCTestCase {
  @MainActor
  func testConfigurationUsesOnlyScreenAndSystemAudioAtBoundedNativeSize() throws {
    for (input, expected) in [
      (CGSize(width: 5120, height: 2880), CGSize(width: 3840, height: 2160)),
      (CGSize(width: 2880, height: 5120), CGSize(width: 2160, height: 3840)),
      (CGSize(width: 3000, height: 3000), CGSize(width: 2160, height: 2160)),
      (CGSize(width: 601, height: 399), CGSize(width: 600, height: 398)),
    ] {
      let config = try ScreenRecordingEngine.configuration(mode: .window, pixels: input, crop: nil)
      XCTAssertEqual(CGSize(width: config.width, height: config.height), expected)
      XCTAssertFalse(config.scalesToFit)
      XCTAssertTrue(config.showsCursor)
      XCTAssertEqual(config.minimumFrameInterval, CMTime(value: 1, timescale: 30))
      XCTAssertEqual(config.queueDepth, 3)
      XCTAssertEqual(config.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
      XCTAssertTrue(config.capturesAudio)
      XCTAssertTrue(config.excludesCurrentProcessAudio)
      XCTAssertEqual(config.channelCount, 2)
      XCTAssertEqual(config.sampleRate, 48_000)
      if #available(macOS 15, *) { XCTAssertFalse(config.captureMicrophone) }
      let settings = RecordingWriter.videoSettings(expected)
      XCTAssertEqual(settings[AVVideoCodecKey] as? AVVideoCodecType, .h264)
      let spec = try XCTUnwrap(settings[AVVideoEncoderSpecificationKey] as? [String: Bool])
      XCTAssertEqual(
        spec[kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String], true)
    }
  }

  @MainActor
  func testAnInvalidRegionNeverBecomesAFullScreenCapture() throws {
    let pixels = CGSize(width: 400, height: 200)
    let rect = CGRect(x: 2.5, y: 9.5, width: 200, height: 100)
    let config = try ScreenRecordingEngine.configuration(mode: .region, pixels: pixels, crop: rect)
    XCTAssertEqual(config.sourceRect, rect)
    for invalid: CGRect? in [nil, .zero, CGRect(x: -1, y: 0, width: 10, height: 10), .infinite] {
      XCTAssertThrowsError(
        try ScreenRecordingEngine.configuration(mode: .region, pixels: pixels, crop: invalid))
    }
    XCTAssertThrowsError(
      try ScreenRecordingEngine.configuration(mode: .display, pixels: pixels, crop: rect))
    XCTAssertThrowsError(
      try ScreenRecordingEngine.configuration(mode: .window, pixels: .zero, crop: nil))
  }

  func testDelayedPacketWithTwoSwitchesPreservesChannelsTimeAndInput() throws {
    let mute = RecordingAudio(enabled: true)
    let audio = try Self.audio(at: .zero, count: 120, sound: true)
    let samples = try Self.channels(audio)
    XCTAssertTrue(try mute.applyingMute(to: audio) === audio)
    // Fractional sample boundaries round toward silence.
    try mute.setEnabled(false, at: CMTime(value: 21, timescale: 96_000))
    try mute.setEnabled(true, at: CMTime(value: 179, timescale: 96_000))
    let result = try mute.applyingMute(to: audio)
    XCTAssertEqual(result.presentationTimeStamp, audio.presentationTimeStamp)
    XCTAssertEqual(result.duration, audio.duration)
    XCTAssertEqual(try Self.channels(audio), samples)
    var expected = samples
    for plane in expected.indices {
      expected[plane].replaceSubrange(10..<90, with: repeatElement(0, count: 80))
    }
    XCTAssertEqual(try Self.channels(result), expected)
  }

  func testClockLossAndUnconsumedChangeOverflowFailClosed() throws {
    let audio = try Self.audio(at: .zero, count: 120, sound: true)
    let mute = RecordingAudio(enabled: true)
    XCTAssertThrowsError(try mute.setEnabled(true, at: .invalid))
    XCTAssertTrue(try Self.channels(mute.applyingMute(to: audio)).joined().allSatisfy { $0 == 0 })
    for index in 0..<256 {
      try mute.setEnabled(index.isMultiple(of: 2), at: CMTime(value: Int64(index), timescale: 100))
    }
    XCTAssertThrowsError(try mute.setEnabled(true, at: CMTime(value: 3, timescale: 1)))
    XCTAssertTrue(try Self.channels(mute.applyingMute(to: audio)).joined().allSatisfy { $0 == 0 })
  }

  func testPacketStraddlingTheFirstVideoFrameCannotStoreEarlierSound() throws {
    let gate = RecordingAudio(enabled: true)
    let packet = try Self.audio(at: .zero, count: 240, sound: true)
    let original = try Self.channels(packet)
    let result = try gate.applyingMute(to: packet, startingAt: CMTime(value: 61, timescale: 96_000))
    for (index, samples) in try Self.channels(result).enumerated() {
      XCTAssertTrue(samples.prefix(31).allSatisfy { $0 == 0 })
      XCTAssertEqual(samples.dropFirst(31), original[index].dropFirst(31))
    }
  }

  func testNonemptyUnplayableFileCannotPassVerification() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data([1, 2, 3, 4]).write(to: url)
    do {
      try await RecordingWriter.verify(url)
      XCTFail("Damaged sample reported as playable")
    } catch {}
  }

  func testStaticDesktopKeepsSixtySecondsWithAndWithoutSound() async throws {
    try await Self.checkMovie(seconds: 60, staticPicture: true, muted: true)
    try await Self.checkMovie(seconds: 60, staticPicture: true, muted: false)
  }

  func testStoppingDuringAnUnpacedBurstStillFinishesAPlayableVideo() async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    let size = CGSize(width: 1920, height: 1080)
    let writer = try RecordingWriter(url: url, size: size, mute: RecordingAudio(enabled: false))
    let source = try Self.frame(at: .zero, luma: 150, size: size)
    // Overrun the hardware queue on purpose. Immediately submitting an
    // unguarded final frame here can raise an Objective-C exception.
    for i in 0..<30 {
      let timing = CMSampleTimingInfo(
        duration: .invalid,
        presentationTimeStamp: CMTime(value: Int64(i), timescale: 30), decodeTimeStamp: .invalid)
      _ = try writer.appendVideo(CMSampleBuffer(copying: source, withNewTiming: [timing]))
    }
    XCTAssertEqual(writer.submittedFrames + writer.droppedFrames, 30)
    XCTAssertGreaterThan(writer.submittedFrames, 0)
    try await Self.finish(writer, at: CMTime(value: 1, timescale: 1), url: url)
  }

  private static func finish(_ writer: RecordingWriter, at end: CMTime, url: URL) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      do {
        try writer.finish(at: end) { continuation.resume() }
      } catch { continuation.resume(throwing: error) }
    }
    XCTAssertTrue(writer.completed)
    try await RecordingWriter.verify(url)
  }

  /// Set TEST_RUNNER_PULSE_RECORDING_STRESS=1 for the 30-minute media timeline.
  /// Only synthesized packets are encoded, at the speed of the hardware.
  func testSyntheticAudioAndVideoCuesAndMuteSurviveTheMP4RoundTrip() async throws {
    let stress = ProcessInfo.processInfo.environment["PULSE_RECORDING_STRESS"] == "1"
    try await Self.checkMovie(seconds: stress ? 1800 : 6, staticPicture: false, muted: false)
  }

  private static func checkMovie(seconds: Int, staticPicture: Bool, muted: Bool) async throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString + ".mp4")
    defer { try? FileManager.default.removeItem(at: url) }
    let mute = RecordingAudio(enabled: !muted)
    let writer = try RecordingWriter(url: url, size: CGSize(width: 320, height: 180), mute: mute)
    let end = seconds * 10
    func time(_ index: Int) -> CMTime { CMTime(value: Int64(index + 10_000), timescale: 10) }
    let first = try frame(at: time(0), luma: 30)
    XCTAssertTrue(try writer.appendVideo(first))
    XCTAssertFalse(try writer.appendVideo(first))
    let tone = try audio(at: time(0), count: 4800, sound: true)
    let silence = try audio(at: time(0), count: 4800, sound: false)
    if !staticPicture {
      try mute.setEnabled(false, at: time(10))
      try mute.setEnabled(true, at: time(20))
    }
    for i in 0..<end {
      // The accelerated synthetic producer can run far faster than real time.
      // No sleeps or retries are used in the actual capture path.
      let limit = ContinuousClock.now + .seconds(3)
      while !writer.canAcceptAudio && .now < limit { try await Task.sleep(for: .milliseconds(1)) }
      try autoreleasepool {
        if !staticPicture && [5, 6, end - 5].contains(i) {
          _ = try writer.appendVideo(frame(at: time(i), luma: i == 6 ? 30 : 210))
        }
        let timing = CMSampleTimingInfo(
          duration: CMTime(value: 1, timescale: 48_000),
          presentationTimeStamp: time(i), decodeTimeStamp: .invalid)
        let sounding = staticPicture || (5..<25).contains(i) || i >= end - 5
        let packet = try CMSampleBuffer(copying: sounding ? tone : silence, withNewTiming: [timing])
        try writer.appendAudio(packet)
      }
    }
    XCTAssertEqual(writer.droppedFrames, 0)
    try await finish(writer, at: time(end), url: url)
    let asset = AVURLAsset(url: url)
    let tracks = try await asset.load(.tracks)
    let video = try XCTUnwrap(tracks.first { $0.mediaType == .video })
    let audioTrack = try XCTUnwrap(tracks.first { $0.mediaType == .audio })
    let videoDuration = try await video.load(.timeRange).duration.seconds
    let audioDuration = try await audioTrack.load(.timeRange).duration.seconds
    XCTAssertEqual(videoDuration, Double(seconds), accuracy: 0.01)
    XCTAssertEqual(audioDuration, Double(seconds), accuracy: 0.05)
    let generator = AVAssetImageGenerator(asset: asset)
    generator.requestedTimeToleranceAfter = .zero
    generator.requestedTimeToleranceBefore = .zero
    let tail = try await generator.image(
      at: CMTime(value: Int64(seconds * 100 - 5), timescale: 100))
    XCTAssertEqual(tail.image.width, 320)
    let firstSound = try firstAudibleTime(asset, track: audioTrack, start: 0, length: 0.9)
    if staticPicture {
      if muted {
        XCTAssertNil(firstSound)
      } else {
        XCTAssertEqual(try XCTUnwrap(firstSound), 0, accuracy: 0.05)
      }
      return
    }
    let lastSound = try firstAudibleTime(
      asset, track: audioTrack, start: Double(seconds - 1), length: 1)
    XCTAssertNil(try firstAudibleTime(asset, track: audioTrack, start: 1.1, length: 0.8))
    XCTAssertNotNil(try firstAudibleTime(asset, track: audioTrack, start: 2.1, length: 0.3))
    let times = try brightFrameTimes(asset, track: video)
    let startError = try XCTUnwrap(firstSound) - XCTUnwrap(times.first)
    let endError = try XCTUnwrap(lastSound) - XCTUnwrap(times.last { $0 < Double(seconds) - 0.1 })
    XCTAssertEqual(startError, 0, accuracy: 0.1)
    XCTAssertEqual(endError, 0, accuracy: 0.1)
    print("Synthetic recording \(seconds)s, start/end audio offsets \(startError)s, \(endError)s")
  }

  private static func brightFrameTimes(_ movie: AVAsset, track: AVAssetTrack) throws -> [Double] {
    let reader = try AVAssetReader(asset: movie)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      ])
    reader.add(output)
    guard reader.startReading() else { throw RecordingFailure.verification }
    defer { reader.cancelReading() }
    var results: [Double] = []
    while let sample = output.copyNextSampleBuffer() {
      guard let pixel = sample.imageBuffer else { continue }
      CVPixelBufferLockBaseAddress(pixel, .readOnly)
      defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
      let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(pixel, 0))
      if bytes.load(as: UInt8.self) > 100 { results.append(sample.presentationTimeStamp.seconds) }
    }
    return results
  }

  private static func firstAudibleTime(
    _ movie: AVAsset, track: AVAssetTrack, start: Double, length: Double
  )
    throws -> Double?
  {
    let reader = try AVAssetReader(asset: movie)
    reader.timeRange = CMTimeRange(
      start: CMTime(seconds: start, preferredTimescale: 48_000),
      duration: CMTime(seconds: length, preferredTimescale: 48_000))
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32,
        AVLinearPCMIsFloatKey: true,
        AVLinearPCMIsNonInterleaved: true,
      ])
    reader.add(output)
    guard reader.startReading() else { throw RecordingFailure.verification }
    defer { reader.cancelReading() }
    var received = false
    while let sample = output.copyNextSampleBuffer() {
      guard sample.numSamples > 0 else { continue }
      received = true
      let left = try XCTUnwrap(channels(sample).first)
      if let index = left.firstIndex(where: { abs($0) > 0.05 }) {
        return sample.presentationTimeStamp.seconds + Double(index) / 48_000
      }
    }
    XCTAssertTrue(received)
    return nil
  }

  private static func channels(_ sample: CMSampleBuffer) throws -> [[Float]] {
    try sample.withAudioBufferList { buffers, _ in
      try buffers.map { buffer in
        let data = try XCTUnwrap(buffer.mData).assumingMemoryBound(to: Float.self)
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.mDataByteSize) / 4))
      }
    }
  }

  private static func frame(
    at time: CMTime, luma: Int32, size: CGSize = CGSize(width: 320, height: 180)
  ) throws -> CMSampleBuffer {
    var image: CVPixelBuffer?
    let result = CVPixelBufferCreate(
      kCFAllocatorDefault, Int(size.width), Int(size.height),
      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
      [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image)
    guard result == kCVReturnSuccess, let image else { throw RecordingFailure.encoder }
    CVPixelBufferLockBaseAddress(image, [])
    for i in 0..<2 {
      if let bytes = CVPixelBufferGetBaseAddressOfPlane(image, i) {
        memset(
          bytes, i == 0 ? luma : 128,
          CVPixelBufferGetBytesPerRowOfPlane(image, i) * CVPixelBufferGetHeightOfPlane(image, i))
      }
    }
    CVPixelBufferUnlockBaseAddress(image, [])
    let timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
    return try CMSampleBuffer(
      imageBuffer: image, formatDescription: CMVideoFormatDescription(imageBuffer: image),
      sampleTiming: timing)
  }

  private static func audio(at time: CMTime, count: Int, sound: Bool) throws -> CMSampleBuffer {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    var samples = [Float](repeating: 0, count: count * 2)
    if sound {
      for i in 0..<count {
        samples[i] = Float(sin(Double(i) * 2 * .pi / 48) * 0.3)
        samples[count + i] = -samples[i]
      }
    }
    let length = samples.count * MemoryLayout<Float>.stride
    let block = try CMBlockBuffer(length: length)
    guard
      CMBlockBufferReplaceDataBytes(
        with: &samples, blockBuffer: block, offsetIntoDestination: 0,
        dataLength: length) == noErr
    else { throw RecordingFailure.audio }
    var result: CMSampleBuffer?
    guard
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault,
        dataBuffer: block, formatDescription: format.formatDescription, sampleCount: count,
        presentationTimeStamp: time, packetDescriptions: nil, sampleBufferOut: &result) == noErr,
      let result
    else { throw RecordingFailure.audio }
    return result
  }
}
