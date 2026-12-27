import AVFoundation
import VideoToolbox

enum RecordingFailure: LocalizedError {
  case source, noFrame, encoder, audio, interrupted, backpressure, write, verification, windowClosed

  var errorDescription: String? {
    switch self {
    case .source: PulseLocalization.string("Select a valid screen, window, or area again.")
    case .noFrame:
      PulseLocalization.string("No video frame arrived. Check the selected content and try again.")
    case .encoder:
      PulseLocalization.string(
        "Hardware video encoding is unavailable. Try a smaller area or retry later.")
    case .audio:
      PulseLocalization.string(
        "System audio could not be recorded. Check your screen recording permission and try again.")
    case .interrupted: PulseLocalization.string("Screen recording was interrupted.")
    case .backpressure:
      PulseLocalization.string("Recording could not keep up. Try a smaller area or a faster drive.")
    case .write:
      PulseLocalization.string(
        "Could not write the video. Check the folder and available disk space.")
    case .verification: PulseLocalization.string("The recorded video could not be verified.")
    case .windowClosed: PulseLocalization.string("The selected window closed.")
    }
  }
}

/// Owned by the stream's serial sample queue. No additional queue of pixel
/// buffers is maintained here. The encoder owns its own bounded input pool.
final class RecordingWriter {
  private let writer: AVAssetWriter
  private let video: AVAssetWriterInput
  private let audio: AVAssetWriterInput
  private let mute: RecordingAudio
  private var origin: CMTime?
  private var lastFrame: CMSampleBuffer?
  private var firstBlockedFrame: CMTime?
  private(set) var submittedFrames = 0
  private(set) var droppedFrames = 0

  init(url: URL, size: CGSize, mute: RecordingAudio) throws {
    self.mute = mute
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    self.writer = writer
    let videoSettings = Self.videoSettings(size)
    guard writer.canApply(outputSettings: videoSettings, forMediaType: .video) else {
      throw RecordingFailure.encoder
    }
    video = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
    video.expectsMediaDataInRealTime = true
    video.mediaTimeScale = 60_000
    guard writer.canAdd(video) else { throw RecordingFailure.encoder }
    writer.add(video)
    let audioSettings: [String: Any] = [
      AVFormatIDKey: kAudioFormatMPEG4AAC, AVNumberOfChannelsKey: 2,
      AVSampleRateKey: 48_000, AVEncoderBitRateKey: 160_000,
    ]
    guard writer.canApply(outputSettings: audioSettings, forMediaType: .audio) else {
      throw RecordingFailure.audio
    }
    audio = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
    audio.expectsMediaDataInRealTime = true
    guard writer.canAdd(audio) else { throw RecordingFailure.audio }
    writer.add(audio)
    guard writer.startWriting() else { throw RecordingFailure.write }
  }

  static func videoSettings(_ size: CGSize) -> [String: Any] {
    let bitrate = max(1_000_000, Int(size.width * size.height * 4))
    return [
      AVVideoCodecKey: AVVideoCodecType.h264,
      AVVideoWidthKey: Int(size.width), AVVideoHeightKey: Int(size.height),
      AVVideoEncoderSpecificationKey: [
        kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder as String: true
      ],
      AVVideoColorPropertiesKey: [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
      ],
      AVVideoCompressionPropertiesKey: [
        AVVideoAverageBitRateKey: bitrate, AVVideoExpectedSourceFrameRateKey: 30,
        AVVideoMaxKeyFrameIntervalKey: 60, AVVideoAllowFrameReorderingKey: false,
      ],
    ]
  }

  /// Only a successful first append is allowed to start the menu bar timer.
  func appendVideo(_ sample: CMSampleBuffer) throws -> Bool {
    let time = sample.presentationTimeStamp
    guard time.isNumeric, sample.imageBuffer != nil else { return false }
    if let lastFrame, time <= lastFrame.presentationTimeStamp { return false }
    guard writer.status == .writing else { throw RecordingFailure.write }
    let first = lastFrame == nil
    if first {
      writer.startSession(atSourceTime: time)
      origin = time
    }
    guard video.isReadyForMoreMediaData else {
      if first { throw RecordingFailure.encoder }
      droppedFrames += 1
      if let firstBlockedFrame {
        if CMTimeSubtract(time, firstBlockedFrame).seconds >= 1 {
          throw RecordingFailure.backpressure
        }
      } else {
        firstBlockedFrame = time
      }
      return false
    }
    guard video.append(sample) else {
      throw first ? RecordingFailure.encoder : RecordingFailure.write
    }
    lastFrame = sample
    submittedFrames += 1
    firstBlockedFrame = nil
    return first
  }

  func appendAudio(_ sample: CMSampleBuffer) throws {
    guard let origin, sample.numSamples > 0 else { return }
    if sample.duration.isNumeric, CMTimeAdd(sample.presentationTimeStamp, sample.duration) <= origin
    {
      return
    }
    guard writer.status == .writing else { throw RecordingFailure.write }
    guard canAcceptAudio else { throw RecordingFailure.backpressure }
    let gated = try mute.applyingMute(to: sample, startingAt: origin)
    guard audio.append(gated) else { throw RecordingFailure.write }
  }

  func cancel() {
    if writer.status == .writing { writer.cancelWriting() }
  }

  var completed: Bool { writer.status == .completed }
  var canAcceptAudio: Bool { audio.isReadyForMoreMediaData }
  var waitingForVideo: Bool { writer.status == .writing && !video.isReadyForMoreMediaData }

  func finish(at time: CMTime, completion: @escaping @Sendable () -> Void) throws {
    guard writer.status == .writing, let lastFrame else { throw RecordingFailure.write }
    let tick = CMTime(value: 1, timescale: 600)
    let minimumEnd = CMTimeAdd(lastFrame.presentationTimeStamp, tick)
    let end = time.isNumeric ? max(minimumEnd, time) : minimumEnd
    // A static desktop can supply just one frame. A duration marker alone
    // doesn't extend a single raw frame passed through the hardware encoder.
    let tail = CMTimeSubtract(end, tick)
    let nextFrame = CMTimeAdd(lastFrame.presentationTimeStamp, CMTime(value: 1, timescale: 30))
    if tail >= nextFrame {
      let timing = CMSampleTimingInfo(
        duration: tick, presentationTimeStamp: tail, decodeTimeStamp: .invalid)
      let copy = try CMSampleBuffer(copying: lastFrame, withNewTiming: [timing])
      // A saturated writer raises an Objective-C exception on append, even at
      // shutdown. After the bounded drain, preserve already accepted frames.
      if video.isReadyForMoreMediaData {
        guard video.append(copy) else { throw RecordingFailure.write }
      }
    }
    self.lastFrame = nil
    writer.endSession(atSourceTime: end)
    video.markAsFinished()
    audio.markAsFinished()
    writer.finishWriting(completionHandler: completion)
  }

  static func verify(_ url: URL) async throws {
    let movie = AVURLAsset(url: url)
    guard try await movie.load(.isPlayable),
      let track = try await movie.loadTracks(withMediaType: .video).first,
      try await track.load(.timeRange).duration.seconds > 0
    else { throw RecordingFailure.verification }
    let reader = try AVAssetReader(asset: movie)
    let output = AVAssetReaderTrackOutput(
      track: track,
      outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
      ])
    output.alwaysCopiesSampleData = false
    guard reader.canAdd(output) else { throw RecordingFailure.verification }
    reader.add(output)
    defer { reader.cancelReading() }
    guard reader.startReading() else { throw RecordingFailure.verification }
    // AVAssetReader can return a decoder reset marker before the first frame.
    while let sample = output.copyNextSampleBuffer() {
      if sample.imageBuffer != nil { return }
    }
    throw RecordingFailure.verification
  }
}
