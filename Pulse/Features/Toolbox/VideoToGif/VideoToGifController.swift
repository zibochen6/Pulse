import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class VideoToGifController: ObservableObject {
  static let presetKey = "toolboxVideoToGifPreset"

  @Published private(set) var preset: GifCompressionPreset
  @Published private(set) var phase: GifConversionPhase = .idle
  @Published private(set) var copied = false
  @Published private(set) var currentSourceURL: URL?

  private(set) var lastGeneratedOutputURL: URL?
  private var lastCompletedResult: GifConversionResult?

  var onActivityChanged: ((Bool) -> Void)?

  private let defaults: UserDefaults
  private let converter: any VideoToGifConverting
  private let writeToPasteboard: (URL) -> Bool
  private var conversionTask: Task<Void, Never>?
  private var conversionGeneration = 0
  private var copyResetTask: Task<Void, Never>?

  init(
    defaults: UserDefaults = .standard,
    converter: any VideoToGifConverting = VideoToGifConverter(),
    writeToPasteboard: ((URL) -> Bool)? = nil
  ) {
    self.defaults = defaults
    self.converter = converter
    self.writeToPasteboard = writeToPasteboard ?? Self.writeGifToPasteboard
    if let raw = defaults.string(forKey: Self.presetKey),
      let stored = GifCompressionPreset(rawValue: raw)
    {
      self.preset = stored
    } else {
      self.preset = .balanced
    }
  }

  var isConverting: Bool {
    if case .converting = phase { return true }
    return false
  }

  var hasFFmpeg: Bool { converter.toolPaths.ffmpeg != nil }
  var hasGifsicle: Bool { converter.toolPaths.gifsicle != nil }

  func handleDroppedURLs(_ urls: [URL]) {
    guard let match = urls.first(where: { VideoToGifFormat.isSupportedVideoFile($0) }) else {
      setPhase(
        .failed(
          sourceName: urls.first?.lastPathComponent,
          message: VideoToGifError.unsupportedFile.localizedDescription))
      return
    }
    convert(url: match, reuseOutput: false)
  }

  func selectPreset(_ newPreset: GifCompressionPreset) {
    guard preset != newPreset else { return }
    preset = newPreset
    defaults.set(newPreset.rawValue, forKey: Self.presetKey)
    guard let currentSourceURL else { return }
    switch phase {
    case .completed, .failed, .converting:
      convert(url: currentSourceURL, reuseOutput: true)
    case .idle:
      break
    }
  }

  func convert(url: URL, reuseOutput: Bool = false) {
    conversionTask?.cancel()
    conversionTask = nil
    clearCopyFeedback()

    let previousOutput = reuseOutput ? lastGeneratedOutputURL : nil
    if !reuseOutput {
      lastGeneratedOutputURL = nil
      lastCompletedResult = nil
    }

    currentSourceURL = url
    conversionGeneration += 1
    let generation = conversionGeneration
    let chosenPreset = preset
    let sourceName = url.lastPathComponent
    setPhase(.converting(sourceName: sourceName, stage: .probing, progress: 0))

    let converter = self.converter
    let onProgress: @Sendable (GifConversionStage, Double?) -> Void = { [weak self] stage, progress in
      Task { @MainActor [weak self] in
        guard let self, self.conversionGeneration == generation, self.isConverting else {
          return
        }
        self.setPhase(.converting(sourceName: sourceName, stage: stage, progress: progress))
      }
    }
    conversionTask = Task { [weak self] in
      do {
        let result = try await converter.convert(
          sourceURL: url,
          preset: chosenPreset,
          preferredOutputURL: previousOutput,
          onProgress: onProgress
        )
        guard let self, self.conversionGeneration == generation, !Task.isCancelled else { return }
        self.conversionTask = nil
        self.lastGeneratedOutputURL = result.outputURL
        self.lastCompletedResult = result
        self.setPhase(.completed(result))
      } catch is CancellationError {
        guard let self, self.conversionGeneration == generation else { return }
        self.conversionTask = nil
        self.restoreAfterCancel()
      } catch VideoToGifError.cancelled {
        guard let self, self.conversionGeneration == generation else { return }
        self.conversionTask = nil
        self.restoreAfterCancel()
      } catch {
        guard let self, self.conversionGeneration == generation, !Task.isCancelled else { return }
        self.conversionTask = nil
        self.setPhase(.failed(sourceName: sourceName, message: error.localizedDescription))
      }
    }
  }

  func retry() {
    guard let currentSourceURL else { return }
    convert(url: currentSourceURL, reuseOutput: lastGeneratedOutputURL != nil)
  }

  func cancel() {
    guard isConverting || conversionTask != nil else { return }
    conversionGeneration += 1
    conversionTask?.cancel()
    conversionTask = nil
    restoreAfterCancel()
  }

  func reset() {
    conversionGeneration += 1
    conversionTask?.cancel()
    conversionTask = nil
    clearCopyFeedback()
    currentSourceURL = nil
    lastGeneratedOutputURL = nil
    lastCompletedResult = nil
    setPhase(.idle)
  }

  @discardableResult
  func copyOutput() -> Bool {
    guard case .completed(let result) = phase, writeToPasteboard(result.outputURL) else {
      clearCopyFeedback()
      return false
    }
    if !copied { copied = true }
    copyResetTask?.cancel()
    copyResetTask = Task { [weak self] in
      try? await Task.sleep(for: .seconds(2))
      guard !Task.isCancelled else { return }
      self?.copied = false
    }
    return true
  }

  func revealInFinder() {
    guard case .completed(let result) = phase else { return }
    NSWorkspace.shared.activateFileViewerSelecting([result.outputURL])
  }

  func saveCopy(to destinationURL: URL) throws {
    guard case .completed(let result) = phase else {
      throw VideoToGifError.fileUnreadable
    }
    let fm = FileManager.default
    if result.outputURL.standardizedFileURL == destinationURL.standardizedFileURL {
      return
    }
    if fm.fileExists(atPath: destinationURL.path) {
      let staged = destinationURL.deletingLastPathComponent()
        .appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID())")
      try fm.copyItem(at: result.outputURL, to: staged)
      defer {
        if fm.fileExists(atPath: staged.path) { try? fm.removeItem(at: staged) }
      }
      _ = try fm.replaceItemAt(destinationURL, withItemAt: staged)
    } else {
      try fm.copyItem(at: result.outputURL, to: destinationURL)
    }
  }

  func clearCopyFeedback() {
    copyResetTask?.cancel()
    copyResetTask = nil
    if copied { copied = false }
  }

  private func restoreAfterCancel() {
    if let lastCompletedResult {
      setPhase(.completed(lastCompletedResult))
    } else {
      setPhase(.idle)
    }
  }

  private func setPhase(_ newPhase: GifConversionPhase) {
    let wasActive = isConverting
    phase = newPhase
    let isNowActive = isConverting
    if wasActive != isNowActive {
      onActivityChanged?(isNowActive)
    }
  }

  static func writeGifToPasteboard(_ url: URL) -> Bool {
    let pasteboard = NSPasteboard.general
    let item = NSPasteboardItem()
    item.setString(url.absoluteString, forType: .fileURL)
    if let data = try? Data(contentsOf: url), !data.isEmpty {
      item.setData(data, forType: NSPasteboard.PasteboardType(UTType.gif.identifier))
    }
    pasteboard.clearContents()
    return pasteboard.writeObjects([item])
  }
}
