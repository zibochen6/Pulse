import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct VideoToGifToolPaths: Equatable, Sendable {
  let ffmpeg: URL?
  let ffprobe: URL?
  let gifsicle: URL?

  static let none = VideoToGifToolPaths(ffmpeg: nil, ffprobe: nil, gifsicle: nil)
}

enum VideoToGifBinaryLocator {
  static func discover(
    environment: [String: String] = ProcessInfo.processInfo.environment
  ) -> VideoToGifToolPaths {
    VideoToGifToolPaths(
      ffmpeg: locate(binary: "ffmpeg", envKey: "PULSE_FFMPEG_BIN", environment: environment),
      ffprobe: locate(binary: "ffprobe", envKey: "PULSE_FFPROBE_BIN", environment: environment),
      gifsicle: locate(binary: "gifsicle", envKey: "PULSE_GIFSICLE_BIN", environment: environment)
    )
  }

  private static func locate(
    binary: String, envKey: String, environment: [String: String]
  ) -> URL? {
    let fm = FileManager.default
    if let override = environment[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !override.isEmpty
    {
      let url = URL(fileURLWithPath: override)
      if fm.isExecutableFile(atPath: url.path) { return url }
      return nil
    }

    let standardDirectories = [
      "/opt/homebrew/bin",
      "/usr/local/bin",
      "/opt/local/bin",
      "/usr/bin",
    ]
    let pathDirectories = (environment["PATH"] ?? "")
      .split(separator: ":")
      .map(String.init)
      .filter { !$0.isEmpty }

    var checked = Set<String>()
    for directory in standardDirectories + pathDirectories {
      let candidate = URL(fileURLWithPath: directory).appendingPathComponent(binary).path
      guard checked.insert(candidate).inserted else { continue }
      if fm.isExecutableFile(atPath: candidate) {
        return URL(fileURLWithPath: candidate)
      }
    }
    return nil
  }
}

protocol VideoToGifConverting: Sendable {
  var toolPaths: VideoToGifToolPaths { get }

  func convert(
    sourceURL: URL,
    preset: GifCompressionPreset,
    preferredOutputURL: URL?,
    onProgress: @escaping @Sendable (GifConversionStage, Double?) -> Void
  ) async throws -> GifConversionResult
}

struct VideoToGifConverter: VideoToGifConverting {
  let toolPaths: VideoToGifToolPaths
  let fallbackOutputDirectory: URL

  init(
    toolPaths: VideoToGifToolPaths = VideoToGifBinaryLocator.discover(),
    fallbackOutputDirectory: URL = FileManager.default.urls(
      for: .downloadsDirectory, in: .userDomainMask
    )[0]
  ) {
    self.toolPaths = toolPaths
    self.fallbackOutputDirectory = fallbackOutputDirectory
  }

  // MARK: - Pure Helpers

  static func targetDimensions(
    sourceWidth: Int, sourceHeight: Int, maxDimension: Int
  ) -> (width: Int, height: Int) {
    let safeW = max(1, sourceWidth)
    let safeH = max(1, sourceHeight)
    let safeMax = max(1, maxDimension)
    let longest = max(safeW, safeH)
    guard longest > safeMax else {
      return (safeW, safeH)
    }
    let scale = Double(safeMax) / Double(longest)
    let outW = max(1, Int((Double(safeW) * scale).rounded()))
    let outH = max(1, Int((Double(safeH) * scale).rounded()))
    return (outW, outH)
  }

  static func effectiveFPS(sourceFPS: Double, targetFPS: Double) -> Double {
    let desired = max(1.0, targetFPS)
    let capped = (sourceFPS > 0 && sourceFPS.isFinite) ? min(sourceFPS, desired) : desired
    return max(1.0, (capped * 10.0).rounded() / 10.0)
  }

  static func resolveOutputURL(
    for sourceURL: URL,
    preferredOutputURL: URL?,
    fallbackDirectory: URL
  ) -> URL {
    let fm = FileManager.default
    if let preferredOutputURL {
      let parent = preferredOutputURL.deletingLastPathComponent()
      if isWritableDirectory(parent, fileManager: fm) {
        return preferredOutputURL
      }
    }

    let sourceDir = sourceURL.deletingLastPathComponent()
    let targetDir = isWritableDirectory(sourceDir, fileManager: fm) ? sourceDir : fallbackDirectory
    let rawStem = sourceURL.deletingPathExtension().lastPathComponent
    let stem = rawStem.isEmpty ? "converted" : rawStem
    let baseStem = sourceURL.pathExtension.lowercased() == "gif" ? "\(stem)-compressed" : stem

    var candidate = targetDir.appendingPathComponent("\(baseStem).gif")
    if !fm.fileExists(atPath: candidate.path) {
      return candidate
    }
    var index = 2
    while index < 10_000 {
      candidate = targetDir.appendingPathComponent("\(baseStem) \(index).gif")
      if !fm.fileExists(atPath: candidate.path) {
        return candidate
      }
      index += 1
    }
    return targetDir.appendingPathComponent("\(baseStem)-\(UUID().uuidString.prefix(8)).gif")
  }

  private static func isWritableDirectory(_ url: URL, fileManager: FileManager) -> Bool {
    var isDir: ObjCBool = false
    guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
      return false
    }
    return fileManager.isWritableFile(atPath: url.path)
  }

  private static func formatFPSForFilter(_ fps: Double) -> String {
    if fps.rounded() == fps {
      return String(Int(fps))
    }
    return String(format: "%.1f", fps)
  }

  // MARK: - Conversion Entry

  func convert(
    sourceURL: URL,
    preset: GifCompressionPreset,
    preferredOutputURL: URL?,
    onProgress: @escaping @Sendable (GifConversionStage, Double?) -> Void
  ) async throws -> GifConversionResult {
    try Task.checkCancellation()
    let fm = FileManager.default
    var isDirectory: ObjCBool = false
    guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory),
      !isDirectory.boolValue
    else {
      throw VideoToGifError.fileUnreadable
    }
    guard VideoToGifFormat.isSupportedVideoFile(sourceURL) else {
      throw VideoToGifError.unsupportedFile
    }

    onProgress(.probing, 0.03)
    let metadata = try await probeMetadata(sourceURL: sourceURL)
    try Task.checkCancellation()

    let dims = Self.targetDimensions(
      sourceWidth: metadata.width, sourceHeight: metadata.height, maxDimension: preset.maxDimension)
    let fps = Self.effectiveFPS(sourceFPS: metadata.frameRate, targetFPS: preset.fps)
    let outputURL = Self.resolveOutputURL(
      for: sourceURL,
      preferredOutputURL: preferredOutputURL,
      fallbackDirectory: fallbackOutputDirectory
    )

    if let ffmpeg = toolPaths.ffmpeg {
      return try await convertWithFFmpeg(
        ffmpeg: ffmpeg,
        gifsicle: toolPaths.gifsicle,
        sourceURL: sourceURL,
        outputURL: outputURL,
        metadata: metadata,
        targetWidth: dims.width,
        targetHeight: dims.height,
        fps: fps,
        preset: preset,
        onProgress: onProgress
      )
    }

    return try await convertWithNativeImageIO(
      sourceURL: sourceURL,
      outputURL: outputURL,
      metadata: metadata,
      targetWidth: dims.width,
      targetHeight: dims.height,
      fps: fps,
      preset: preset,
      onProgress: onProgress
    )
  }

  // MARK: - Metadata Probing

  private func probeMetadata(sourceURL: URL) async throws -> VideoMetadata {
    let fileSize =
      ((try? FileManager.default.attributesOfItem(atPath: sourceURL.path)[.size]) as? NSNumber)?
      .int64Value ?? 0
    if let avMeta = try? await probeWithAVFoundation(sourceURL: sourceURL, fileSize: fileSize),
      avMeta.width > 0, avMeta.height > 0, avMeta.duration > 0
    {
      return avMeta
    }

    if let ffprobe = toolPaths.ffprobe,
      let probeMeta = try? await probeWithFFprobe(
        ffprobe: ffprobe, sourceURL: sourceURL, fileSize: fileSize),
      probeMeta.width > 0, probeMeta.height > 0, probeMeta.duration > 0
    {
      return probeMeta
    }

    if sourceURL.pathExtension.lowercased() == "gif",
      let gifMeta = probeGifWithImageIO(sourceURL: sourceURL, fileSize: fileSize),
      gifMeta.width > 0, gifMeta.height > 0
    {
      return gifMeta
    }

    throw VideoToGifError.emptyVideo
  }

  private func probeWithAVFoundation(sourceURL: URL, fileSize: Int64) async throws -> VideoMetadata
  {
    let asset = AVURLAsset(url: sourceURL)
    let cmDuration = try await asset.load(.duration)
    let duration = cmDuration.seconds.isFinite ? max(0, cmDuration.seconds) : 0
    let tracks = try await asset.loadTracks(withMediaType: .video)
    guard let track = tracks.first else {
      throw VideoToGifError.emptyVideo
    }
    let naturalSize = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let transformed = naturalSize.applying(transform)
    let width = max(0, Int(abs(transformed.width).rounded()))
    let height = max(0, Int(abs(transformed.height).rounded()))
    let nominalFPS = Double(try await track.load(.nominalFrameRate))
    let frameRate = (nominalFPS.isFinite && nominalFPS > 0) ? nominalFPS : 0
    return VideoMetadata(
      width: width, height: height, duration: duration, frameRate: frameRate, fileSize: fileSize)
  }

  private func probeWithFFprobe(
    ffprobe: URL, sourceURL: URL, fileSize: Int64
  ) async throws -> VideoMetadata {
    let args = [
      "-v", "error",
      "-select_streams", "v:0",
      "-show_entries", "stream=width,height,r_frame_rate,avg_frame_rate:format=duration",
      "-of", "json",
      sourceURL.path,
    ]
    let output = try await runCapturedCommand(executable: ffprobe, arguments: args)
    guard let object = try? JSONSerialization.jsonObject(with: output) as? [String: Any] else {
      throw VideoToGifError.emptyVideo
    }
    let stream = (object["streams"] as? [[String: Any]])?.first
    let width = (stream?["width"] as? NSNumber)?.intValue ?? 0
    let height = (stream?["height"] as? NSNumber)?.intValue ?? 0
    let format = object["format"] as? [String: Any]
    let durationString = (format?["duration"] as? String) ?? ""
    let duration =
      Double(durationString) ?? (format?["duration"] as? NSNumber)?.doubleValue ?? 0
    let avgRate = Self.parseRationalFrameRate(stream?["avg_frame_rate"] as? String)
    let rawRate = Self.parseRationalFrameRate(stream?["r_frame_rate"] as? String)
    let fps = avgRate > 0 ? avgRate : rawRate
    return VideoMetadata(
      width: width, height: height, duration: max(0, duration), frameRate: fps, fileSize: fileSize)
  }

  private static func parseRationalFrameRate(_ raw: String?) -> Double {
    guard let raw, !raw.isEmpty else { return 0 }
    let parts = raw.split(separator: "/")
    if parts.count == 2,
      let num = Double(parts[0]),
      let den = Double(parts[1]),
      den > 0
    {
      let value = num / den
      return value.isFinite ? max(0, value) : 0
    }
    if let value = Double(raw), value.isFinite {
      return max(0, value)
    }
    return 0
  }

  private func probeGifWithImageIO(sourceURL: URL, fileSize: Int64) -> VideoMetadata? {
    guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else { return nil }
    let count = CGImageSourceGetCount(source)
    guard count > 0 else { return nil }
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let width = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
    let height = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
    var totalDuration = 0.0
    for index in 0..<count {
      let frameProps = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
      let gifProps = frameProps?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
      let delay =
        (gifProps?[kCGImagePropertyGIFUnclampedDelayTime] as? NSNumber)?.doubleValue
        ?? (gifProps?[kCGImagePropertyGIFDelayTime] as? NSNumber)?.doubleValue
        ?? 0.1
      totalDuration += max(0.02, delay)
    }
    let fps = totalDuration > 0 ? Double(count) / totalDuration : 10
    return VideoMetadata(
      width: width, height: height, duration: max(0.1, totalDuration), frameRate: fps,
      fileSize: fileSize)
  }

  // MARK: - FFmpeg + Gifsicle Pipeline

  private func convertWithFFmpeg(
    ffmpeg: URL,
    gifsicle: URL?,
    sourceURL: URL,
    outputURL: URL,
    metadata: VideoMetadata,
    targetWidth: Int,
    targetHeight: Int,
    fps: Double,
    preset: GifCompressionPreset,
    onProgress: @escaping @Sendable (GifConversionStage, Double?) -> Void
  ) async throws -> GifConversionResult {
    let fm = FileManager.default
    let workDir = fm.temporaryDirectory.appendingPathComponent(
      "PulseVideoToGif-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workDir) }

    let paletteURL = workDir.appendingPathComponent("palette.png")
    let rawGifURL = workDir.appendingPathComponent("raw.gif")
    let optGifURL = workDir.appendingPathComponent("opt.gif")
    let stderrURL = workDir.appendingPathComponent("stderr.log")

    let fpsFilter = Self.formatFPSForFilter(fps)
    let scaleAndFPS = "fps=\(fpsFilter),scale=\(targetWidth):\(targetHeight):flags=lanczos"

    // Pass 1: Generate optimized diff palette
    onProgress(.generatingPalette, 0.08)
    let paletteArgs = [
      "-hide_banner", "-loglevel", "error",
      "-i", sourceURL.path,
      "-vf", "\(scaleAndFPS),palettegen=max_colors=\(preset.maxColors):stats_mode=diff",
      "-y", paletteURL.path,
    ]
    try await runSubprocess(
      executable: ffmpeg,
      arguments: paletteArgs,
      stderrURL: stderrURL,
      progressDuration: nil,
      onProgressRatio: nil
    )
    try Task.checkCancellation()

    // Pass 2: Encode GIF using Bayer dithering and rectangle diff optimization
    onProgress(.encoding, 0.15)
    let encodeArgs = [
      "-hide_banner", "-loglevel", "error",
      "-i", sourceURL.path,
      "-i", paletteURL.path,
      "-lavfi",
      "\(scaleAndFPS)[x];[x][1:v]paletteuse=dither=bayer:bayer_scale=\(preset.bayerScale):diff_mode=rectangle",
      "-loop", "0",
      "-progress", "pipe:1",
      "-nostats",
      "-y", rawGifURL.path,
    ]
    try await runSubprocess(
      executable: ffmpeg,
      arguments: encodeArgs,
      stderrURL: stderrURL,
      progressDuration: metadata.duration,
      onProgressRatio: { ratio in
        onProgress(.encoding, 0.15 + 0.65 * min(1, max(0, ratio)))
      }
    )
    try Task.checkCancellation()

    guard Self.isValidGIF(at: rawGifURL) else {
      throw VideoToGifError.conversionFailed("FFmpeg did not produce a valid GIF.")
    }

    var finalURL = rawGifURL
    var engine: GifConversionEngine = .ffmpegOnly
    if let gifsicle {
      onProgress(.optimizing, 0.85)
      var optArgs = ["-O3"]
      if preset.lossy > 0 {
        optArgs.append("--lossy=\(preset.lossy)")
      }
      optArgs.append(contentsOf: ["--no-warnings", "-o", optGifURL.path, rawGifURL.path])
      if (try? await runSubprocess(
        executable: gifsicle,
        arguments: optArgs,
        stderrURL: stderrURL,
        progressDuration: nil,
        onProgressRatio: nil
      )) != nil {
        try Task.checkCancellation()
        let rawSize = Self.fileSize(at: rawGifURL)
        let optSize = Self.fileSize(at: optGifURL)
        if Self.isValidGIF(at: optGifURL), optSize > 0, optSize < rawSize {
          finalURL = optGifURL
        }
        engine = .ffmpegAndGifsicle
      } else {
        try Task.checkCancellation()
      }
    }

    try Self.installOutput(from: finalURL, to: outputURL)
    let dims = Self.gifPixelDimensions(at: outputURL) ?? (targetWidth, targetHeight)
    let outputSize = Self.fileSize(at: outputURL)
    onProgress(.optimizing, 1.0)

    return GifConversionResult(
      sourceURL: sourceURL,
      outputURL: outputURL,
      sourceSize: metadata.fileSize,
      outputSize: outputSize,
      outputWidth: dims.0,
      outputHeight: dims.1,
      fps: fps,
      duration: metadata.duration,
      preset: preset,
      engine: engine
    )
  }

  // MARK: - Native AVAssetImageGenerator + ImageIO Fallback

  private func convertWithNativeImageIO(
    sourceURL: URL,
    outputURL: URL,
    metadata: VideoMetadata,
    targetWidth: Int,
    targetHeight: Int,
    fps: Double,
    preset: GifCompressionPreset,
    onProgress: @escaping @Sendable (GifConversionStage, Double?) -> Void
  ) async throws -> GifConversionResult {
    let fm = FileManager.default
    let workDir = fm.temporaryDirectory.appendingPathComponent(
      "PulseVideoToGifNative-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workDir) }

    let tempGifURL = workDir.appendingPathComponent("native.gif")
    let duration = max(0.1, metadata.duration)
    let frameCount = max(1, Int((duration * fps).rounded()))
    let frameDelay = 1.0 / max(1.0, fps)

    onProgress(.encoding, 0.1)
    try await Task.detached(priority: .userInitiated) {
      let asset = AVURLAsset(url: sourceURL)
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: targetWidth, height: targetHeight)
      generator.requestedTimeToleranceBefore = .zero
      generator.requestedTimeToleranceAfter = .zero

      guard
        let destination = CGImageDestinationCreateWithURL(
          tempGifURL as CFURL, UTType.gif.identifier as CFString, frameCount, nil)
      else {
        throw VideoToGifError.conversionFailed("Could not create GIF destination.")
      }

      let fileProperties: [CFString: Any] = [
        kCGImagePropertyGIFDictionary: [
          kCGImagePropertyGIFLoopCount: 0
        ]
      ]
      CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

      let frameProperties: [CFString: Any] = [
        kCGImagePropertyGIFDictionary: [
          kCGImagePropertyGIFDelayTime: frameDelay,
          kCGImagePropertyGIFUnclampedDelayTime: frameDelay,
        ]
      ]

      var written = 0
      for index in 0..<frameCount {
        try Task.checkCancellation()
        let timeSeconds = min(duration, Double(index) * frameDelay)
        let time = CMTime(seconds: timeSeconds, preferredTimescale: 600)
        if let cgImage = try? generator.copyCGImage(at: time, actualTime: nil) {
          CGImageDestinationAddImage(destination, cgImage, frameProperties as CFDictionary)
          written += 1
        }
        let ratio = Double(index + 1) / Double(frameCount)
        onProgress(.encoding, 0.1 + 0.85 * ratio)
      }

      guard written > 0, CGImageDestinationFinalize(destination) else {
        throw VideoToGifError.conversionFailed("Could not encode video frames into GIF.")
      }
    }.value

    guard Self.isValidGIF(at: tempGifURL) else {
      throw VideoToGifError.conversionFailed("Native encoder did not produce a valid GIF.")
    }

    try Self.installOutput(from: tempGifURL, to: outputURL)
    let dims = Self.gifPixelDimensions(at: outputURL) ?? (targetWidth, targetHeight)
    let outputSize = Self.fileSize(at: outputURL)
    onProgress(.optimizing, 1.0)

    return GifConversionResult(
      sourceURL: sourceURL,
      outputURL: outputURL,
      sourceSize: metadata.fileSize,
      outputSize: outputSize,
      outputWidth: dims.0,
      outputHeight: dims.1,
      fps: fps,
      duration: metadata.duration,
      preset: preset,
      engine: .nativeImageIO
    )
  }

  // MARK: - Subprocess Execution & Cancellation

  private final class ActiveProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func start(_ process: Process) throws {
      lock.lock()
      defer { lock.unlock() }
      if cancelled {
        throw VideoToGifError.cancelled
      }
      try process.run()
      self.process = process
    }

    func cancel() {
      lock.lock()
      cancelled = true
      let running = process
      lock.unlock()
      if let running, running.isRunning {
        running.terminate()
        let pid = running.processIdentifier
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
          if running.isRunning {
            Darwin.kill(pid, SIGKILL)
          }
        }
      }
    }

    func clear() {
      lock.lock()
      process = nil
      lock.unlock()
    }
  }

  private func runSubprocess(
    executable: URL,
    arguments: [String],
    stderrURL: URL,
    progressDuration: Double?,
    onProgressRatio: (@Sendable (Double) -> Void)?
  ) async throws {
    try Task.checkCancellation()
    let box = ActiveProcessBox()
    try await withTaskCancellationHandler {
      try await Task.detached(priority: .userInitiated) {
        let fm = FileManager.default
        if fm.fileExists(atPath: stderrURL.path) {
          try? fm.removeItem(at: stderrURL)
        }
        fm.createFile(atPath: stderrURL.path, contents: nil)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderrHandle.close() }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = stderrHandle

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        try box.start(process)
        defer { box.clear() }

        // Continuously drain stdout so FFmpeg never blocks on a full pipe buffer.
        let reader = stdoutPipe.fileHandleForReading
        var lineBuffer = Data()
        while true {
          let chunk = reader.availableData
          if chunk.isEmpty { break }
          if let duration = progressDuration, duration > 0, let onProgressRatio {
            lineBuffer.append(chunk)
            while let newlineRange = lineBuffer.firstRange(of: Data([0x0A])) {
              let lineData = lineBuffer.subdata(in: 0..<newlineRange.lowerBound)
              lineBuffer.removeSubrange(0..<newlineRange.upperBound)
              if let line = String(data: lineData, encoding: .utf8),
                line.hasPrefix("out_time_us="),
                let micros = Double(line.dropFirst("out_time_us=".count)),
                micros.isFinite, micros >= 0
              {
                let seconds = micros / 1_000_000.0
                onProgressRatio(min(1.0, max(0.0, seconds / duration)))
              }
            }
          }
        }
        try? reader.close()
        process.waitUntilExit()

        if Task.isCancelled {
          throw VideoToGifError.cancelled
        }
        if process.terminationReason == .uncaughtSignal {
          throw VideoToGifError.cancelled
        }
        guard process.terminationStatus == 0 else {
          let stderrText =
            (try? String(contentsOf: stderrURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
          let concise = stderrText.split(separator: "\n").suffix(3).joined(separator: " ")
          throw VideoToGifError.conversionFailed(concise)
        }
      }.value
    } onCancel: {
      box.cancel()
    }
  }

  private func runCapturedCommand(executable: URL, arguments: [String]) async throws -> Data {
    let box = ActiveProcessBox()
    return try await withTaskCancellationHandler {
      try await Task.detached(priority: .userInitiated) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe

        try box.start(process)
        defer { box.clear() }

        let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        try? stdoutPipe.fileHandleForReading.close()
        process.waitUntilExit()
        if Task.isCancelled { throw VideoToGifError.cancelled }
        guard process.terminationStatus == 0 else {
          throw VideoToGifError.emptyVideo
        }
        return data
      }.value
    } onCancel: {
      box.cancel()
    }
  }

  // MARK: - File Utilities

  private static func installOutput(from source: URL, to destination: URL) throws {
    let fm = FileManager.default
    let parent = destination.deletingLastPathComponent()
    let staged = parent.appendingPathComponent(".\(destination.lastPathComponent).tmp-\(UUID())")
    try fm.copyItem(at: source, to: staged)
    defer {
      if fm.fileExists(atPath: staged.path) {
        try? fm.removeItem(at: staged)
      }
    }
    if fm.fileExists(atPath: destination.path) {
      _ = try fm.replaceItemAt(destination, withItemAt: staged)
    } else {
      try fm.moveItem(at: staged, to: destination)
    }
  }

  private static func fileSize(at url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?
      .int64Value ?? 0
  }

  static func isValidGIF(at url: URL) -> Bool {
    guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
    defer { try? handle.close() }
    guard let header = try? handle.read(upToCount: 6), header.count >= 4,
      let prefix = String(data: header.prefix(4), encoding: .ascii)
    else { return false }
    return prefix == "GIF8" && fileSize(at: url) > 0
  }

  private static func gifPixelDimensions(at url: URL) -> (Int, Int)? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
      let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
      width > 0, height > 0
    else { return nil }
    return (width, height)
  }
}
