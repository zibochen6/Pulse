import AVFAudio
import Foundation

/// One reader per active voice, confined to the audio scheduling queue.
/// Long files never need a full decode in memory. A short clip fits in one
/// buffer and can loop entirely on the player node without repeated seeks.
final class FocusLoopReader {
  enum Failure: Error {
    case invalidAudio
    case unavailableOutput
  }

  private let file: AVAudioFile
  private let head: AVAudioPCMBuffer?
  private let overlap: AVAudioFrameCount
  private var position: AVAudioFramePosition = 0
  private var end: AVAudioFramePosition
  let format: AVAudioFormat
  let capacity: AVAudioFrameCount
  let fitsInBuffer: Bool

  init(url: URL, seamless: Bool) throws {
    let file = try AVAudioFile(forReading: url)
    let format = file.processingFormat
    guard file.length > 0, (1...2).contains(format.channelCount),
      (1...384_000).contains(format.sampleRate), format.commonFormat == .pcmFormatFloat32,
      !format.isInterleaved
    else { throw Failure.invalidAudio }
    self.file = file
    self.format = format
    end = file.length
    capacity = max(1, AVAudioFrameCount(format.sampleRate / 4))
    fitsInBuffer = file.length <= capacity
    // The personal default already contains the edit. For an arbitrary
    // replacement, mix at most a quarter of the source into its tail.
    overlap = seamless ? 0 : AVAudioFrameCount(min(file.length / 4, Int64(format.sampleRate * 0.1)))
    if overlap > 1 {
      guard let head = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: overlap) else {
        throw Failure.invalidAudio
      }
      try file.read(into: head, frameCount: overlap)
      guard head.frameLength == overlap else { throw Failure.invalidAudio }
      self.head = head
      position = AVAudioFramePosition(overlap)
    } else {
      head = nil
    }
  }

  func makeBuffer() throws -> AVAudioPCMBuffer {
    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
      throw Failure.invalidAudio
    }
    try fill(buffer)
    return buffer
  }

  /// The queue schedules even the final partial buffer. The first frame
  /// of the next one follows it immediately on the same player timeline.
  func fill(_ buffer: AVAudioPCMBuffer) throws {
    if position >= end {
      position = AVAudioFramePosition(head?.frameLength ?? 0)
      file.framePosition = position
    }
    // Do not request frames past EOF. Compressed sources can return a
    // shorter last packet than their container's declared duration.
    let count = AVAudioFrameCount(min(end - position, AVAudioFramePosition(capacity)))
    try file.read(into: buffer, frameCount: count)
    guard buffer.frameLength > 0 else { throw Failure.invalidAudio }
    if buffer.frameLength < count {
      end = position + AVAudioFramePosition(buffer.frameLength)
    }

    if let head {
      let start = end - AVAudioFramePosition(overlap)
      let offset = Int(start - position)
      let first = max(0, offset)
      let last = min(Int(buffer.frameLength), offset + Int(overlap))
      if first < last {
        guard let source = head.floatChannelData, let output = buffer.floatChannelData else {
          throw Failure.invalidAudio
        }
        for frame in first..<last {
          let index = frame - offset
          let t = Float(index) / Float(overlap - 1)
          // Complementary smoothstep weights preserve a constant signal
          // and cannot create an overshoot for correlated material.
          let mix = t * t * (3 - 2 * t)
          for channel in 0..<Int(format.channelCount) {
            let tail = output[channel][frame]
            output[channel][frame] = tail + (source[channel][index] - tail) * mix
          }
        }
      }
    }
    position += AVAudioFramePosition(buffer.frameLength)
  }
}
