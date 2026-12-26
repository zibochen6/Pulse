import AppKit
import Foundation
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class ToolboxTests: XCTestCase {
  func testWindowLifecyclePinToggleAndTransparency() async throws {
    let suite = "PulseToolboxWindow.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let config = AppConfig(defaults: defaults, loginItemService: runtime.loginItemService)
    let presentation = ToolboxPresentation(defaults: defaults)
    XCTAssertTrue(presentation.isPinnedOnTop)

    let controller = ToolboxWindowController(
      config: config, presentation: presentation, rootView: Text("Toolbox"))
    let window = try XCTUnwrap(controller.window)
    var openChanges: [Bool] = []
    controller.onOpenChanged = { openChanges.append($0) }

    XCTAssertEqual(window.level, .floating)
    XCTAssertTrue(window.collectionBehavior.contains(.moveToActiveSpace))

    presentation.isPinnedOnTop = false
    XCTAssertEqual(window.level, .normal)
    XCTAssertFalse(window.collectionBehavior.contains(.moveToActiveSpace))
    XCTAssertFalse(ToolboxPresentation(defaults: defaults).isPinnedOnTop)

    presentation.isPinnedOnTop = true
    XCTAssertEqual(window.level, .floating)

    window.ignoresMouseEvents = true
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    controller.prepareToOpen()
    controller.open()
    XCTAssertTrue(controller.isOpen)
    XCTAssertTrue(controller.window === window)
    XCTAssertEqual(window.contentView?.frame.size, ToolboxWindowController.contentSize)

    func nativeMaterials(in view: NSView) -> [NSVisualEffectView] {
      (view as? NSVisualEffectView).map { [$0] } ?? view.subviews.flatMap(nativeMaterials(in:))
    }
    let content = try XCTUnwrap(window.contentView)
    try await Task.sleep(for: .milliseconds(60))
    content.layoutSubtreeIfNeeded()
    let materials = nativeMaterials(in: content)
    XCTAssertEqual(materials.count, 1)
    XCTAssertEqual(materials.first?.frame.size, ToolboxWindowController.contentSize)
    XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
    XCTAssertTrue(window.titlebarAppearsTransparent)

    config.setWindowTransparencyPercent(0)
    XCTAssertGreaterThan(window.backgroundColor.alphaComponent, 0.99)
    config.setWindowTransparencyPercent(30)
    XCTAssertEqual(window.backgroundColor.alphaComponent, 0)
    config.setSystemReducesTransparency(true)
    XCTAssertGreaterThan(window.backgroundColor.alphaComponent, 0.99)
    config.setSystemReducesTransparency(false)
    XCTAssertEqual(window.backgroundColor.alphaComponent, 0)

    controller.close()
    XCTAssertFalse(controller.isOpen)
    XCTAssertEqual(openChanges.last, false)
  }

  func testExitPolicyBlocksAutomaticInstallForToolboxSurfaceAndJob() {
    let idle = PulseExitPolicy(
      popoverOpen: false, settingsOpen: false,
      hasUnsavedEdits: false, hasPendingWrites: false)
    XCTAssertTrue(idle.canInstallAutomatically)

    var openToolbox = idle
    openToolbox.toolboxOpen = true
    XCTAssertFalse(openToolbox.canInstallAutomatically)

    var activeJob = idle
    activeJob.toolboxJobActive = true
    XCTAssertFalse(activeJob.canInstallAutomatically)
  }

  func testFormatFilteringRejectsDirectoriesAndUnsupportedFiles() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseGifFormat-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let videoDir = tempDir.appendingPathComponent("folder.mp4", isDirectory: true)
    try FileManager.default.createDirectory(at: videoDir, withIntermediateDirectories: true)
    XCTAssertFalse(VideoToGifFormat.isSupportedVideoFile(videoDir))

    for ext in ["mp4", "mov", "m4v", "mkv", "webm", "gif"] {
      let file = tempDir.appendingPathComponent("clip.\(ext)")
      try Data([0]).write(to: file)
      XCTAssertTrue(VideoToGifFormat.isSupportedVideoFile(file), ext)
    }

    for ext in ["txt", "pdf", "png", "jpg"] {
      let file = tempDir.appendingPathComponent("doc.\(ext)")
      try Data([0]).write(to: file)
      XCTAssertFalse(VideoToGifFormat.isSupportedVideoFile(file), ext)
    }
  }

  func testPureDimensionFpsAndOutputResolutionHelpers() throws {
    let landscape = VideoToGifConverter.targetDimensions(
      sourceWidth: 1920, sourceHeight: 1080, maxDimension: 720)
    XCTAssertEqual(landscape.width, 720)
    XCTAssertEqual(landscape.height, 405)

    let portrait = VideoToGifConverter.targetDimensions(
      sourceWidth: 1080, sourceHeight: 1920, maxDimension: 720)
    XCTAssertEqual(portrait.width, 405)
    XCTAssertEqual(portrait.height, 720)

    let noUpscale = VideoToGifConverter.targetDimensions(
      sourceWidth: 480, sourceHeight: 320, maxDimension: 960)
    XCTAssertEqual(noUpscale.width, 480)
    XCTAssertEqual(noUpscale.height, 320)

    XCTAssertEqual(VideoToGifConverter.effectiveFPS(sourceFPS: 8.4, targetFPS: 12), 8.4)
    XCTAssertEqual(VideoToGifConverter.effectiveFPS(sourceFPS: 60, targetFPS: 12), 12.0)
    XCTAssertEqual(VideoToGifConverter.effectiveFPS(sourceFPS: 0, targetFPS: 10), 10.0)

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseGifOutput-\(UUID())", isDirectory: true)
    let fallbackDir = tempDir.appendingPathComponent("fallback", isDirectory: true)
    try FileManager.default.createDirectory(at: fallbackDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let source = tempDir.appendingPathComponent("demo.mp4")
    try Data([1]).write(to: source)

    let first = VideoToGifConverter.resolveOutputURL(
      for: source, preferredOutputURL: nil, fallbackDirectory: fallbackDir)
    XCTAssertEqual(first.lastPathComponent, "demo.gif")

    try Data([1]).write(to: first)
    let second = VideoToGifConverter.resolveOutputURL(
      for: source, preferredOutputURL: nil, fallbackDirectory: fallbackDir)
    XCTAssertEqual(second.lastPathComponent, "demo 2.gif")

    let reused = VideoToGifConverter.resolveOutputURL(
      for: source, preferredOutputURL: first, fallbackDirectory: fallbackDir)
    XCTAssertEqual(reused, first)

    let gifSource = tempDir.appendingPathComponent("anim.gif")
    try Data([1]).write(to: gifSource)
    let compressed = VideoToGifConverter.resolveOutputURL(
      for: gifSource, preferredOutputURL: nil, fallbackDirectory: fallbackDir)
    XCTAssertEqual(compressed.lastPathComponent, "anim-compressed.gif")

    let nonWritableParent = URL(fileURLWithPath: "/nonexistent-\(UUID())/demo.mp4")
    let fallbackOut = VideoToGifConverter.resolveOutputURL(
      for: nonWritableParent, preferredOutputURL: nil, fallbackDirectory: fallbackDir)
    XCTAssertEqual(fallbackOut.deletingLastPathComponent(), fallbackDir)
    XCTAssertEqual(fallbackOut.lastPathComponent, "demo.gif")
  }

  func testEndToEndFFmpegAndNativeConversionPipelines() async throws {
    let tools = VideoToGifBinaryLocator.discover()
    let ffmpeg = try XCTUnwrap(tools.ffmpeg, "Expected ffmpeg installed on this machine")

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseGifE2E-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let source = tempDir.appendingPathComponent("synthetic.mp4")
    let gen = Process()
    gen.executableURL = ffmpeg
    gen.arguments = [
      "-hide_banner", "-loglevel", "error",
      "-f", "lavfi", "-i", "testsrc=duration=1.5:size=1024x576:rate=24",
      "-c:v", "libx264", "-pix_fmt", "yuv420p", "-y", source.path,
    ]
    try gen.run()
    gen.waitUntilExit()
    XCTAssertEqual(gen.terminationStatus, 0)

    let converter = VideoToGifConverter(toolPaths: tools, fallbackOutputDirectory: tempDir)
    var resultsByPreset: [GifCompressionPreset: GifConversionResult] = [:]
    for preset in GifCompressionPreset.allCases {
      let presetDir = tempDir.appendingPathComponent(preset.rawValue, isDirectory: true)
      try FileManager.default.createDirectory(at: presetDir, withIntermediateDirectories: true)
      let preferred = presetDir.appendingPathComponent("out.gif")
      let result = try await converter.convert(
        sourceURL: source, preset: preset, preferredOutputURL: preferred
      ) { _, _ in }
      XCTAssertTrue(VideoToGifConverter.isValidGIF(at: result.outputURL))
      XCTAssertLessThanOrEqual(max(result.outputWidth, result.outputHeight), preset.maxDimension)
      XCTAssertGreaterThan(result.outputSize, 0)
      if tools.gifsicle != nil {
        XCTAssertEqual(result.engine, .ffmpegAndGifsicle)
      }
      resultsByPreset[preset] = result
    }

    let high = try XCTUnwrap(resultsByPreset[.highQuality])
    let compact = try XCTUnwrap(resultsByPreset[.compact])
    XCTAssertLessThan(compact.outputSize, high.outputSize)

    // Verify native AVAssetImageGenerator + ImageIO fallback directly
    let nativeConverter = VideoToGifConverter(
      toolPaths: .none, fallbackOutputDirectory: tempDir)
    let nativeOut = tempDir.appendingPathComponent("native.gif")
    let nativeResult = try await nativeConverter.convert(
      sourceURL: source, preset: .compact, preferredOutputURL: nativeOut
    ) { _, _ in }
    XCTAssertEqual(nativeResult.engine, .nativeImageIO)
    XCTAssertTrue(VideoToGifConverter.isValidGIF(at: nativeResult.outputURL))
    XCTAssertGreaterThan(nativeResult.outputSize, 0)
    XCTAssertLessThanOrEqual(
      max(nativeResult.outputWidth, nativeResult.outputHeight), GifCompressionPreset.compact.maxDimension)
  }

  func testControllerStateMachineDropPresetReconvertCancelAndCopy() async throws {
    let suite = "PulseGifController.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseGifCtrl-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let video = tempDir.appendingPathComponent("sample.mp4")
    let unsupported = tempDir.appendingPathComponent("notes.txt")
    try Data([1]).write(to: video)
    try Data([1]).write(to: unsupported)

    let mock = MockVideoToGifConverter()
    var copiedURL: URL?
    var canCopy = true
    let controller = VideoToGifController(
      defaults: defaults,
      converter: mock,
      writeToPasteboard: { url in
        copiedURL = url
        return canCopy
      })

    var activityEvents: [Bool] = []
    controller.onActivityChanged = { activityEvents.append($0) }

    // Unsupported drop reports failure
    controller.handleDroppedURLs([unsupported])
    guard case .failed = controller.phase else {
      return XCTFail("Expected failure for unsupported file")
    }

    // Valid drop starts conversion immediately and completes
    controller.handleDroppedURLs([video])
    XCTAssertTrue(controller.isConverting)
    try await waitUntil {
      if case .completed = controller.phase { return true }
      return false
    }
    let firstOutput = try XCTUnwrap(controller.lastGeneratedOutputURL)
    XCTAssertEqual(activityEvents.first, true)
    XCTAssertEqual(activityEvents.last, false)

    // Copy output sets copied feedback
    XCTAssertTrue(controller.copyOutput())
    XCTAssertEqual(copiedURL, firstOutput)
    XCTAssertTrue(controller.copied)

    // A failed attempt during the previous confirmation must clear it, without losing the GIF.
    canCopy = false
    XCTAssertFalse(controller.copyOutput())
    XCTAssertFalse(controller.copied)
    canCopy = true
    XCTAssertTrue(controller.copyOutput())
    XCTAssertTrue(controller.copyOutput())
    XCTAssertTrue(controller.copied)

    // Switching preset re-converts immediately and reuses the same output URL
    controller.selectPreset(.compact)
    try await waitUntil {
      await mock.calls.count == 2 && !controller.isConverting
    }
    let calls = await mock.calls
    XCTAssertEqual(calls[1].preset, .compact)
    XCTAssertEqual(calls[1].preferredOutputURL, firstOutput)
    XCTAssertFalse(controller.copied)

    // Cancelling an in-flight conversion restores previous completed result
    await mock.setDelay(.milliseconds(500))
    controller.selectPreset(.highQuality)
    XCTAssertTrue(controller.isConverting)
    controller.cancel()
    XCTAssertFalse(controller.isConverting)
    guard case .completed(let restored) = controller.phase else {
      return XCTFail("Expected previous completed result after cancel")
    }
    XCTAssertEqual(restored.outputURL, firstOutput)
  }

  func testGifCopyConfirmationPreservesButtonSizeInBothLanguages() {
    for language in ["en", "zh-Hans"] {
      for reduced in [false, true] {
        func buttonSize(copied: Bool) -> NSSize {
          let button = GifCopyButton(copied: copied) {}
            .environment(\.locale, Locale(identifier: language))
            .environment(\.pulseReduceMotionOverride, reduced)
          return NSHostingView(rootView: button).fittingSize
        }
        let idle = buttonSize(copied: false)
        let success = buttonSize(copied: true)
        XCTAssertGreaterThan(idle.width, 32, language)
        XCTAssertEqual(success.width, idle.width, accuracy: 0.5, language)
        XCTAssertEqual(success.height, idle.height, accuracy: 0.5, language)
      }
    }
  }

  func testToolboxViewRendersIdleAndCompletedInBothAppearances() async throws {
    let suite = "PulseToolboxRender.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseToolboxRender", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let config = AppConfig(defaults: defaults, loginItemService: runtime.loginItemService)
    let presentation = ToolboxPresentation(defaults: defaults)

    let sampleFile = outDir.appendingPathComponent("sample.mp4")
    let sampleGif = outDir.appendingPathComponent("sample.gif")
    try Data([1]).write(to: sampleFile)
    try Data("GIF89a".utf8).write(to: sampleGif)

    let mock = MockVideoToGifConverter(fixedOutputURL: sampleGif)
    let controller = VideoToGifController(defaults: defaults, converter: mock)

    for stateName in ["idle", "completed"] {
      if stateName == "completed" {
        controller.handleDroppedURLs([sampleFile])
        try await waitUntil {
          if case .completed = controller.phase { return true }
          return false
        }
      }
      for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
        let host = NSHostingView(
          rootView: ToolboxView(
            config: config, presentation: presentation, videoToGif: controller))
        host.appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
        host.frame = NSRect(origin: .zero, size: ToolboxWindowController.contentSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(host.bounds.size, ToolboxWindowController.contentSize)
        for point in [(2, 2), (bitmap.pixelsWide - 2, bitmap.pixelsHigh - 2)] {
          XCTAssertEqual(
            try XCTUnwrap(bitmap.colorAt(x: point.0, y: point.1)).alphaComponent, 1, accuracy: 0.01)
        }
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(
          to: outDir.appendingPathComponent("\(appearanceName.rawValue)-\(stateName).png"))
      }
    }
  }

  func testHostedToolboxWindowCoversTitlebarInBothAppearances() async throws {
    let suite = "PulseToolboxTitlebar.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let outDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseTitlebarRender", isDirectory: true)
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let config = AppConfig(defaults: defaults, loginItemService: runtime.loginItemService)
    config.setWindowTransparencyPercent(25)
    let presentation = ToolboxPresentation(defaults: defaults)
    let videoToGif = VideoToGifController(defaults: defaults, converter: MockVideoToGifConverter())
    let controller = ToolboxWindowController(
      config: config, presentation: presentation,
      rootView: ToolboxView(config: config, presentation: presentation, videoToGif: videoToGif))
    let window = try XCTUnwrap(controller.window)
    window.ignoresMouseEvents = true
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    controller.open()
    defer { controller.close() }

    XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))
    XCTAssertTrue(window.titlebarAppearsTransparent)
    let content = try XCTUnwrap(window.contentView)
    try await Task.sleep(for: .milliseconds(60))

    for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
      window.appearance = try XCTUnwrap(NSAppearance(named: appearanceName))
      content.appearance = window.appearance
      content.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
      content.cacheDisplay(in: content.bounds, to: bitmap)
      let scaleX = CGFloat(bitmap.pixelsWide) / content.bounds.width
      let scaleY = CGFloat(bitmap.pixelsHigh) / content.bounds.height
      let titlebarPixel = try XCTUnwrap(
        bitmap.colorAt(x: Int(360 * scaleX), y: Int(14 * scaleY))?.usingColorSpace(.deviceRGB))
      XCTAssertGreaterThan(titlebarPixel.alphaComponent, 0.4)
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      try png.write(
        to: outDir.appendingPathComponent("toolbox-\(appearanceName.rawValue).png"))
    }
  }

  private func waitUntil(_ predicate: () async -> Bool) async throws {
    for _ in 0..<200 {
      if await predicate() { return }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for condition")
  }
}

private actor MockVideoToGifConverter: VideoToGifConverting {
  struct Call: Sendable {
    let sourceURL: URL
    let preset: GifCompressionPreset
    let preferredOutputURL: URL?
  }

  nonisolated let toolPaths: VideoToGifToolPaths = VideoToGifToolPaths(
    ffmpeg: URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg"),
    ffprobe: URL(fileURLWithPath: "/opt/homebrew/bin/ffprobe"),
    gifsicle: URL(fileURLWithPath: "/opt/homebrew/bin/gifsicle"))

  private let fixedOutputURL: URL?
  private(set) var calls: [Call] = []
  private var delay: Duration = .zero

  init(fixedOutputURL: URL? = nil) {
    self.fixedOutputURL = fixedOutputURL
  }

  func setDelay(_ delay: Duration) {
    self.delay = delay
  }

  func convert(
    sourceURL: URL,
    preset: GifCompressionPreset,
    preferredOutputURL: URL?,
    onProgress: @escaping @Sendable (GifConversionStage, Double?) -> Void
  ) async throws -> GifConversionResult {
    calls.append(Call(sourceURL: sourceURL, preset: preset, preferredOutputURL: preferredOutputURL))
    onProgress(.generatingPalette, 0.25)
    if delay > .zero {
      try await Task.sleep(for: delay)
    }
    try Task.checkCancellation()
    onProgress(.optimizing, 0.9)
    let outputURL =
      fixedOutputURL
      ?? preferredOutputURL
      ?? sourceURL.deletingPathExtension().appendingPathExtension("gif")
    let outSize: Int64 = preset == .compact ? 180_000 : preset == .balanced ? 320_000 : 540_000
    return GifConversionResult(
      sourceURL: sourceURL,
      outputURL: outputURL,
      sourceSize: 1_450_000,
      outputSize: outSize,
      outputWidth: preset.maxDimension,
      outputHeight: preset.maxDimension * 9 / 16,
      fps: preset.fps,
      duration: 4.2,
      preset: preset,
      engine: .ffmpegAndGifsicle
    )
  }
}
