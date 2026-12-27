import AVFoundation
import os

/// The UI records changes on the capture clock. The sample callback consumes
/// them by presentation time, so a delayed buffer cannot leak a muted interval
/// when the user turns sound back on.
final class RecordingAudio: Sendable {
  private struct Timeline {
    var enabled: Bool
    var changes: [(time: CMTime, enabled: Bool)] = []

    mutating func mutedRanges(start: CMTime, frames: Int, rate: CMTimeScale, origin: CMTime?)
      -> [Range<Int>]
    {
      var muted: [Range<Int>] = []
      var offset = 0
      // A packet straddling the first video frame must not put pre-roll audio
      // in the encoded media, even if the MP4 edit list would hide it.
      if let origin, origin > start {
        let prefix = CMTimeConvertScale(
          CMTimeSubtract(origin, start), timescale: rate,
          method: .roundTowardPositiveInfinity)
        offset = min(frames, Int(prefix.value))
        muted.append(0..<offset)
      }
      while let next = changes.first {
        let delta = CMTimeSubtract(next.time, start)
        // Round inwards for audible samples, including fractional boundaries.
        let position = CMTimeConvertScale(
          delta, timescale: rate,
          method: next.enabled ? .roundTowardPositiveInfinity : .roundTowardNegativeInfinity
        ).value
        if position >= frames { break }
        let edge = max(offset, Int(position))
        if !enabled && edge > offset { muted.append(offset..<edge) }
        enabled = next.enabled
        changes.removeFirst()
        offset = edge
      }
      if !enabled && offset < frames { muted.append(offset..<frames) }
      return muted
    }
  }

  private let timeline: OSAllocatedUnfairLock<Timeline>

  init(enabled: Bool) {
    timeline = OSAllocatedUnfairLock(initialState: Timeline(enabled: enabled))
  }

  func setEnabled(_ enabled: Bool, at time: CMTime) throws {
    try timeline.withLock { state in
      guard time.isNumeric, state.changes.count < 256 else {
        state = Timeline(enabled: false)
        throw RecordingFailure.audio
      }
      if (state.changes.last?.enabled ?? state.enabled) != enabled {
        state.changes.append((time, enabled))
      }
    }
  }

  func applyingMute(to sample: CMSampleBuffer, startingAt origin: CMTime? = nil) throws
    -> CMSampleBuffer
  {
    guard let format = sample.formatDescription,
      let audio = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
      audio.mFormatID == kAudioFormatLinearPCM, audio.mSampleRate == 48_000,
      audio.mChannelsPerFrame == 2, (1...16).contains(audio.mBytesPerFrame),
      audio.mFormatFlags & (kAudioFormatFlagIsFloat | kAudioFormatFlagIsSignedInteger) != 0,
      sample.presentationTimeStamp.isNumeric, (1...48_000).contains(sample.numSamples)
    else { throw RecordingFailure.audio }

    let start = sample.presentationTimeStamp
    let count = sample.numSamples
    let muted = timeline.withLock {
      $0.mutedRanges(start: start, frames: count, rate: 48_000, origin: origin)
    }
    guard !muted.isEmpty else { return sample }

    // Never change a buffer owned by ScreenCaptureKit. A fully muted packet
    // only allocates silence. Mixed packets copy audible spans into that block.
    let planes = audio.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0 ? 1 : 2
    let stride = Int(audio.mBytesPerFrame)
    let planeLength = count * stride
    let length = planes * planeLength
    let block = try CMBlockBuffer(length: length)
    guard
      CMBlockBufferFillDataBytes(
        with: 0, blockBuffer: block, offsetIntoDestination: 0,
        dataLength: length) == noErr
    else { throw RecordingFailure.audio }
    if muted != [0..<count] {
      try sample.withAudioBufferList { buffers, _ in
        guard buffers.count == planes else { throw RecordingFailure.audio }
        for (index, buffer) in buffers.enumerated() {
          guard let bytes = buffer.mData, buffer.mDataByteSize >= planeLength else {
            throw RecordingFailure.audio
          }
          var cursor = 0
          for range in muted + [count..<count] {
            if range.lowerBound > cursor {
              let offset = cursor * stride
              guard
                CMBlockBufferReplaceDataBytes(
                  with: bytes.advanced(by: offset),
                  blockBuffer: block, offsetIntoDestination: index * planeLength + offset,
                  dataLength: (range.lowerBound - cursor) * stride) == noErr
              else { throw RecordingFailure.audio }
            }
            cursor = range.upperBound
          }
        }
      }
    }
    var result: CMSampleBuffer?
    guard
      CMAudioSampleBufferCreateReadyWithPacketDescriptions(
        allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
        sampleCount: count, presentationTimeStamp: start, packetDescriptions: nil,
        sampleBufferOut: &result) == noErr, let result
    else { throw RecordingFailure.audio }
    return result
  }
}
