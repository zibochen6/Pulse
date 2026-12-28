import AVFAudio
import Darwin
import Foundation

/// The only mutable pointer is the small selection document. A new import has
/// its own file until validation and the atomic selection change both succeed.
struct FocusAudioStore: Sendable {
  struct Selection: Codable, Equatable, Sendable {
    let id: UUID
    let name: String
  }

  enum Failure: Error {
    case unreadable, noDefault
  }

  let directory: URL
  var defaultURL: URL { directory.appendingPathComponent("rain.wav") }
  private var manifest: URL { directory.appendingPathComponent("current.json") }
  var hasDefault: Bool { Self.isRegularFile(defaultURL) }

  var selected: Selection? {
    guard Self.isRegularFile(manifest),
      let bytes = try? manifest.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      bytes <= 8192, let data = try? Data(contentsOf: manifest),
      let value = try? JSONDecoder().decode(Selection.self, from: data),
      !value.name.isEmpty, !value.name.contains("/"), Self.isRegularFile(url(for: value))
    else { return nil }
    return value
  }

  func url(for selection: Selection) -> URL {
    // Even a damaged manifest cannot name a file outside our own namespace.
    let ext = (selection.name as NSString).pathExtension
    let file = directory.appendingPathComponent("track-\(selection.id.uuidString)")
    guard !ext.isEmpty, ext.utf8.count <= 16,
      ext.utf8.allSatisfy({ $0.isASCIIAlphaNumeric })
    else { return file }
    return file.appendingPathExtension(ext)
  }

  @discardableResult
  func importAudio(_ source: URL) throws -> Selection {
    try Task.checkCancellation()
    guard source.isFileURL, Self.isRegularFile(source) else { throw Failure.unreadable }
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

    let candidate = Selection(id: UUID(), name: source.lastPathComponent)
    let destination = url(for: candidate)
    try Data().write(to: destination, options: .withoutOverwriting)
    do {
      try copy(source, to: destination)
      try validate(destination, seamless: false)
      try Task.checkCancellation()
      try JSONEncoder().encode(candidate).write(to: manifest, options: .atomic)
      return candidate
    } catch {
      Self.unlinkCopy(destination)
      throw error
    }
  }

  func restoreDefault() throws {
    guard hasDefault else { throw Failure.noDefault }
    try validate(defaultURL, seamless: true)
    try Task.checkCancellation()
    // Absence of the selection file means use the local default.
    if unlink(manifest.path) != 0 && errno != ENOENT {
      throw CocoaError(.fileWriteUnknown)
    }
  }

  private static func isRegularFile(_ url: URL) -> Bool {
    guard
      let info = try? url.resourceValues(forKeys: [
        .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
      ])
    else { return false }
    return info.isRegularFile == true && info.isSymbolicLink != true && (info.fileSize ?? 0) > 0
  }

  private func copy(_ source: URL, to destination: URL) throws {
    guard let input = try? FileHandle(forReadingFrom: source) else { throw Failure.unreadable }
    defer { try? input.close() }
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    while true {
      try Task.checkCancellation()
      guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
      try output.write(contentsOf: chunk)
    }
    try output.synchronize()
  }

  private func validate(_ url: URL, seamless: Bool) throws {
    do {
      try Task.checkCancellation()
      let reader = try FocusLoopReader(url: url, seamless: seamless)
      _ = try reader.makeBuffer()
      // Check the rest in bounded reads too. A corrupt late packet shouldn't
      // replace a good selection after only a successful header/intro read.
      let file = try AVAudioFile(forReading: url)
      guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16384)
      else { throw Failure.unreadable }
      while file.framePosition < file.length {
        try Task.checkCancellation()
        let position = file.framePosition
        let frames = min(file.length - position, AVAudioFramePosition(buffer.frameCapacity))
        try file.read(into: buffer, frameCount: AVAudioFrameCount(frames))
        guard buffer.frameLength > 0, file.framePosition > position,
          let channels = buffer.floatChannelData
        else { throw Failure.unreadable }
        // Float PCM can decode successfully even when it contains NaN or infinity.
        for channel in 0..<Int(buffer.format.channelCount) {
          let samples = UnsafeBufferPointer(
            start: channels[channel], count: Int(buffer.frameLength))
          guard samples.allSatisfy({ $0.isFinite }) else { throw Failure.unreadable }
        }
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw seamless ? Failure.noDefault : Failure.unreadable
    }
  }

  fileprivate static func unlinkCopy(_ file: URL) {
    // Never recursively remove a directory, even if a managed file was replaced.
    _ = unlink(file.path)
  }
}

/// The player retains the callback that owns this lease until its old voice
/// has finished fading. A selected copy must survive even if the app exits.
@MainActor
final class FocusAudioSource {
  let url: URL
  let selection: FocusAudioStore.Selection?
  private var retired = false

  init(store: FocusAudioStore, selection: FocusAudioStore.Selection?) {
    self.selection = selection
    url = selection.map { store.url(for: $0) } ?? store.defaultURL
  }

  func retire() { retired = true }

  deinit {
    if retired && selection != nil { FocusAudioStore.unlinkCopy(url) }
  }
}

extension UInt8 {
  fileprivate var isASCIIAlphaNumeric: Bool {
    (48...57).contains(self) || (65...90).contains(self) || (97...122).contains(self)
  }
}
