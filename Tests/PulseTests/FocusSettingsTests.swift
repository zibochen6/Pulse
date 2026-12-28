import AVFAudio
import AppKit
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class FocusSettingsTests: XCTestCase {
  func testGeneralSettingsWithNoSourceRainCustomAudioAndImportFailure() async throws {
    let suite = "PulseFocusSettings.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }
    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let config = AppConfig(defaults: defaults, loginItemService: runtime.loginItemService)
    config.setWindowTransparencyPercent(0)
    let store = FocusAudioStore(directory: root)
    let empty = FocusAudioController(config: config, store: store)
    let emptyHeight = try await render("empty", audio: empty, config: config, defaults: defaults)

    try writeFixture(to: store.defaultURL)
    let audio = FocusAudioController(config: config, store: store)
    defer { audio.shutdown() }
    XCTAssertTrue(audio.hasDefault)
    let rainHeight = try await render("rain", audio: audio, config: config, defaults: defaults)
    XCTAssertEqual(emptyHeight, rainHeight, accuracy: 1)

    let source = root.appendingPathComponent(
      "100% 自定义音频 · " + String(repeating: "Lakeside recording ", count: 6) + "2026.wav")
    try FileManager.default.copyItem(at: store.defaultURL, to: source)
    audio.importAudio(source)
    try await waitForImport(audio)
    XCTAssertEqual(audio.customName, source.lastPathComponent)
    config.setFocusVolumePercent(100)
    config.setFocusChime(.tink)
    let customHeight = try await render("custom", audio: audio, config: config, defaults: defaults)
    XCTAssertEqual(customHeight, rainHeight, accuracy: 1)

    audio.importAudio(root.appendingPathComponent("absent.mp3"))
    try await waitForImport(audio)
    XCTAssertNotNil(audio.errorMessage)
    XCTAssertEqual(audio.customName, source.lastPathComponent)
    let errorHeight = try await render("error", audio: audio, config: config, defaults: defaults)
    XCTAssertGreaterThan(errorHeight, customHeight)
    audio.clearError()
    audio.restoreDefault()
    try await waitForImport(audio)
    XCTAssertNil(audio.customName)
    XCTAssertTrue(audio.hasDefault)
    XCTAssertEqual(config.focusVolumePercent, 100)
    XCTAssertEqual(config.focusChime, .tink)
  }

  private func writeFixture(to url: URL) throws {
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
    buffer.frameLength = buffer.frameCapacity
    let samples = try XCTUnwrap(buffer.floatChannelData)
    samples[0].initialize(repeating: 0, count: Int(buffer.frameLength))
    try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
  }

  private func waitForImport(_ audio: FocusAudioController) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while audio.isImporting, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertFalse(audio.isImporting)
  }

  private func render(
    _ state: String, audio: FocusAudioController, config: AppConfig, defaults: UserDefaults
  ) async throws -> CGFloat {
    // Match General's native content width after its sidebar, margins and card padding.
    let width = SettingsWindowController.contentSize.width - 109 - 48 - 32
    let card = NSHostingView(
      rootView: FocusSoundSettings(config: config, audio: audio).frame(width: width)
        .fixedSize(horizontal: false, vertical: true))
    let height = card.fittingSize.height
    XCTAssertGreaterThan(height, 90)
    XCTAssertLessThan(height, 295)
    guard let output = ProcessInfo.processInfo.environment["PULSE_FOCUS_SETTINGS_OUTPUT"] else {
      return height
    }
    let directory = URL(fileURLWithPath: output, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let tasksURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let settings = SettingsView(
      config: config,
      deepSeekConfiguration: DeepSeekConfiguration(secretStore: runtime.secretStore),
      vipConfiguration: VIPConfiguration(secretStore: runtime.secretStore),
      localTasks: LocalTaskController(store: LocalTaskStore(fileURL: tasksURL)),
      updates: makeInactiveUpdateController(defaults: defaults),
      onDeepSeekCredentialsChanged: {}, onVIPCredentialsChanged: {}, onQuit: {},
      focusAudio: audio)
    let controller = SettingsWindowController(config: config, rootView: settings)
    let window = try XCTUnwrap(controller.window)
    window.ignoresMouseEvents = true
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    window.orderFront(nil)
    defer { controller.close() }
    let content = try XCTUnwrap(window.contentView)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
      content.appearance = window.appearance
      try await Task.sleep(for: .milliseconds(100))
      content.layoutSubtreeIfNeeded()
      XCTAssertEqual(content.bounds.size, SettingsWindowController.contentSize)
      let bitmap = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
      content.cacheDisplay(in: content.bounds, to: bitmap)
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      try png.write(to: directory.appendingPathComponent("\(state)-\(appearance.rawValue).png"))
    }
    return height
  }
}
