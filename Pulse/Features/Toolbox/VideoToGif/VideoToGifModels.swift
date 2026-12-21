import Foundation
import UniformTypeIdentifiers

enum GifCompressionPreset: String, CaseIterable, Identifiable, Codable, Sendable {
  case highQuality
  case balanced
  case compact

  var id: String { rawValue }

  var maxDimension: Int {
    switch self {
    case .highQuality: 960
    case .balanced: 720
    case .compact: 540
    }
  }

  var fps: Double {
    switch self {
    case .highQuality: 15
    case .balanced: 12
    case .compact: 10
    }
  }

  var maxColors: Int {
    switch self {
    case .highQuality: 256
    case .balanced: 192
    case .compact: 128
    }
  }

  var bayerScale: Int {
    switch self {
    case .highQuality: 2
    case .balanced: 3
    case .compact: 4
    }
  }

  var lossy: Int {
    switch self {
    case .highQuality: 20
    case .balanced: 45
    case .compact: 80
    }
  }

  var title: String {
    switch self {
    case .highQuality: PulseLocalization.string("High Quality")
    case .balanced: PulseLocalization.string("Balanced")
    case .compact: PulseLocalization.string("Compact")
    }
  }

  var summary: String {
    switch self {
    case .highQuality: PulseLocalization.string("Crisper detail and smoother motion.")
    case .balanced: PulseLocalization.string("Sharp visuals with much smaller size.")
    case .compact: PulseLocalization.string("Smallest file for quick sharing.")
    }
  }

  var specLabel: String {
    PulseLocalization.format("≤ %lldpx · %lld fps", Int64(maxDimension), Int64(fps))
  }
}

enum GifConversionStage: Equatable, Sendable {
  case probing
  case generatingPalette
  case encoding
  case optimizing

  var title: String {
    switch self {
    case .probing: PulseLocalization.string("Reading video…")
    case .generatingPalette: PulseLocalization.string("Analyzing color palette…")
    case .encoding: PulseLocalization.string("Encoding GIF…")
    case .optimizing: PulseLocalization.string("Compressing GIF…")
    }
  }
}

enum GifConversionEngine: String, Equatable, Sendable {
  case ffmpegAndGifsicle
  case ffmpegOnly
  case nativeImageIO
}

struct VideoMetadata: Equatable, Sendable {
  let width: Int
  let height: Int
  let duration: Double
  let frameRate: Double
  let fileSize: Int64
}

struct GifConversionResult: Equatable, Sendable {
  let sourceURL: URL
  let outputURL: URL
  let sourceSize: Int64
  let outputSize: Int64
  let outputWidth: Int
  let outputHeight: Int
  let fps: Double
  let duration: Double
  let preset: GifCompressionPreset
  let engine: GifConversionEngine

  var sizeDeltaPercent: Int? {
    guard sourceSize > 0 else { return nil }
    return Int(((Double(outputSize) - Double(sourceSize)) / Double(sourceSize) * 100).rounded())
  }
}

enum GifConversionPhase: Equatable, Sendable {
  case idle
  case converting(sourceName: String, stage: GifConversionStage, progress: Double?)
  case completed(GifConversionResult)
  case failed(sourceName: String?, message: String)
}

enum VideoToGifError: LocalizedError, Equatable, Sendable {
  case unsupportedFile
  case fileUnreadable
  case emptyVideo
  case conversionFailed(String)
  case cancelled

  var errorDescription: String? {
    switch self {
    case .unsupportedFile:
      PulseLocalization.string(
        "This file format isn’t supported. Drop an MP4, MOV, MKV, WebM, or GIF file.")
    case .fileUnreadable:
      PulseLocalization.string("Could not read this video file. Check that it exists.")
    case .emptyVideo:
      PulseLocalization.string("This video has no readable frames or duration.")
    case .conversionFailed(let detail):
      if detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        PulseLocalization.string("Could not convert this video to GIF.")
      } else {
        PulseLocalization.format("Conversion failed: %@", detail)
      }
    case .cancelled:
      PulseLocalization.string("Conversion cancelled.")
    }
  }
}

enum VideoToGifFormat {
  static let supportedExtensions: Set<String> = [
    "mp4", "mov", "m4v", "mkv", "webm", "avi", "flv", "wmv", "ts", "gif",
  ]

  static let allowedContentTypes: [UTType] = [.movie, .video, .gif]

  static func isSupportedVideoFile(_ url: URL) -> Bool {
    guard url.isFileURL else { return false }
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    {
      return false
    }
    let ext = url.pathExtension.lowercased()
    if supportedExtensions.contains(ext) { return true }
    if let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
      let type = values.contentType
    {
      return type.conforms(to: .movie) || type.conforms(to: .video)
        || type.conforms(to: .audiovisualContent) || type.conforms(to: .gif)
    }
    if let type = UTType(filenameExtension: ext) {
      return type.conforms(to: .movie) || type.conforms(to: .video)
        || type.conforms(to: .audiovisualContent) || type.conforms(to: .gif)
    }
    return false
  }
}
