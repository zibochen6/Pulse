import AppKit
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class RecordingPanelTests: XCTestCase {
  private let folder = URL(fileURLWithPath: "/Fixture/Movies/Pulse")

  func testMenuItemsAreTemporaryAndOnlyActDuringRecording() throws {
    let model = RecordingPanelModel(directory: folder)
    var items: [OffscreenRecordingItem] = []
    let status = RecordingStatusController(model: model) { _ in
      let item = OffscreenRecordingItem()
      items.append(item)
      return item
    }
    var stops = 0
    model.stop = { stops += 1 }
    model.toggleAudio = { [weak model] in model?.audioEnabled.toggle() }
    for phase in [RecordingPhase.idle, .choosing, .picking, .preparing] {
      model.phase = phase
      status.update()
    }
    XCTAssertTrue(items.isEmpty)
    for cycle in 1...20 {
      model.startedAt = Date()
      model.stopShortcut = "⌃⌥⌘R"
      model.phase = .recording
      status.update()
      let stop = try XCTUnwrap(items.first?.control)
      let audio = try XCTUnwrap(items.last?.control)
      XCTAssertTrue(stop.isEnabled)
      XCTAssertEqual(stop.toolTip, model.stopAction)
      XCTAssertEqual(stop.accessibilityLabel(), model.stopAction)
      XCTAssertEqual(audio.accessibilityLabel(), model.audioAction)
      XCTAssertEqual(audio.toolTip, model.audioAction)
      let enabled = model.audioEnabled
      XCTAssertTrue(audio.sendAction(audio.action, to: audio.target))
      XCTAssertNotEqual(model.audioEnabled, enabled)
      status.update()
      XCTAssertEqual(items.count, 2)
      XCTAssertEqual(audio.toolTip, model.audioAction)
      XCTAssertTrue(stop.sendAction(stop.action, to: stop.target))
      model.phase = .saving
      status.update()
      XCTAssertFalse(stop.isEnabled)
      XCTAssertTrue(stop.title.hasSuffix(PulseLocalization.string("Saving…")))
      XCTAssertEqual(items.map(\.removals), [0, 1])
      // An already queued click cannot stop twice or change the saved audio.
      _ = stop.sendAction(stop.action, to: stop.target)
      _ = audio.sendAction(audio.action, to: audio.target)
      XCTAssertEqual(stops, cycle)
      XCTAssertNotEqual(model.audioEnabled, enabled)
      model.phase = cycle.isMultiple(of: 2) ? .saved : .failed
      status.update()
      status.update()
      XCTAssertEqual(items.map(\.removals), [1, 1])
      items.removeAll()
    }
  }

  func testMenuClockAndAccessibleActions() {
    let start = Date(timeIntervalSince1970: 10_000)
    for (delta, expected) in [
      (-1.0, "00:00"), (59.9, "00:59"), (60, "01:00"),
      (3599, "59:59"), (3600, "1:00:00"), (90061, "25:01:01"),
    ] {
      XCTAssertEqual(
        RecordingStatusController.elapsed(since: start, now: start.addingTimeInterval(delta)),
        expected)
    }
    XCTAssertEqual(RecordingStatusController.elapsed(since: nil, now: start), "00:00")
    let model = RecordingPanelModel(directory: folder)
    XCTAssertEqual(model.stopAction, PulseLocalization.string("Stop Recording"))
    model.stopShortcut = "⌃⌥⌘R"
    XCTAssertTrue(model.stopAction.hasSuffix("⌃⌥⌘R"))
    XCTAssertEqual(model.audioAction, PulseLocalization.string("Mute system audio in recording"))
    model.audioEnabled = false
    XCTAssertEqual(model.audioAction, PulseLocalization.string("Record system audio"))
  }

  func testLongErrorsKeepControlsWithinThePanelWithReducedMotion() throws {
    let model = RecordingPanelModel(directory: folder)
    model.sourceName = String(repeating: "Long title ", count: 60)
    model.mode = .region
    model.message = String(repeating: "Cannot open the selected volume.\n", count: 80)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      for phase in [RecordingPhase.choosing, .failed] {
        model.phase = phase
        let host = NSHostingView(
          rootView:
            RecordingPanelView(model: model).environment(\.pulseReduceMotionOverride, true))
        host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.frame = NSRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
        XCTAssertEqual(host.frame.width, 420)
        XCTAssertLessThan(host.frame.height, 340)
      }
    }
  }

  func testSelectionRequiresExplicitStartAndKeepsActionsInPlace() async throws {
    let model = RecordingPanelModel(directory: folder)
    model.phase = .choosing
    var picked: [RecordingMode] = []
    var starts = 0
    var folders = 0
    model.pick = { picked.append($0) }
    model.start = { starts += 1 }
    model.chooseDirectory = { folders += 1 }
    model.toggleAudio = { [weak model] in model?.audioEnabled.toggle() }
    let panel = offscreen(model)
    defer { panel.close() }
    try await settle(panel)
    let initial = panel.frame
    try click(panel, 350, 28)
    XCTAssertEqual(starts, 0)
    for x in [70.0, 190, 310] {
      try click(panel, x, initial.height - 28)
    }
    XCTAssertEqual(picked, [.display, .window, .region])
    XCTAssertEqual(starts, 0)
    model.mode = .window
    model.sourceName = String(repeating: "Long window name ", count: 20)
    try await settle(panel)
    let selected = panel.frame
    XCTAssertGreaterThan(selected.height, initial.height)
    try click(panel, 372, selected.height - 64)
    XCTAssertEqual(picked, [.display, .window, .region, .window])
    XCTAssertEqual(starts, 0)
    model.message = "Choose a different folder. The selected volume is no longer attached."
    try await settle(panel)
    let warning = panel.frame
    XCTAssertGreaterThan(warning.height, selected.height)
    XCTAssertEqual(warning.minY, initial.minY)
    try click(panel, 195, 28)
    XCTAssertEqual(folders, 1)
    model.message = nil
    try await settle(panel)
    try click(panel, 55, 28)
    XCTAssertFalse(model.audioEnabled)
    try await settle(panel)
    XCTAssertLessThan(panel.frame.height, selected.height)
    XCTAssertEqual(panel.frame.minY, initial.minY)
    try click(panel, 55, 28)
    XCTAssertTrue(model.audioEnabled)
    try await settle(panel)
    try click(panel, 350, 28)
    XCTAssertEqual(starts, 1)
  }

  func testCloseAndEscapeOnlyRequestCancellation() async throws {
    let model = RecordingPanelModel(directory: folder)
    model.phase = .preparing
    var cancelled = 0
    var stopped = 0
    model.cancel = { cancelled += 1 }
    model.stop = { stopped += 1 }
    let panel = offscreen(model)
    defer { panel.close() }
    try await settle(panel)
    panel.sendEvent(
      try XCTUnwrap(
        NSEvent.keyEvent(
          with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
          windowNumber: panel.windowNumber, context: nil, characters: "\u{1B}",
          charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53)))
    XCTAssertEqual(cancelled, 1)
    model.phase = .recording
    try await settle(panel)
    panel.performClose(nil)
    try click(panel, 394, panel.frame.height - 26)
    XCTAssertEqual(cancelled, 3)
    XCTAssertEqual(stopped, 0)
    XCTAssertTrue(panel.isVisible)
  }

  func testRecordingAndResultButtonsCannotRestartCapture() async throws {
    let model = RecordingPanelModel(directory: folder)
    model.phase = .recording
    model.stopShortcut = "⌃⌥⌘R"
    var stopped = 0
    var revealed = 0
    var retried = 0
    model.stop = { stopped += 1 }
    model.reveal = { revealed += 1 }
    model.retry = { retried += 1 }
    model.start = { XCTFail("Only the explicit start button may begin capture") }
    model.toggleAudio = { [weak model] in model?.audioEnabled.toggle() }
    let panel = offscreen(model)
    defer { panel.close() }
    try await settle(panel)
    try click(panel, 55, 28)
    XCTAssertFalse(model.audioEnabled)
    try click(panel, 350, 28)
    XCTAssertEqual(stopped, 1)
    model.phase = .saving
    try await settle(panel)
    try click(panel, 350, 28)
    XCTAssertEqual(stopped, 1)
    XCTAssertEqual(revealed, 0)
    model.phase = .saved
    model.resultURL = folder.appendingPathComponent("Pulse-test.mp4")
    try await settle(panel)
    try click(panel, 350, 28)
    XCTAssertEqual(revealed, 1)
    let saved = panel.frame
    model.message = "The window closed before the end of the recording."
    try await settle(panel)
    XCTAssertGreaterThan(panel.frame.height, saved.height)
    model.phase = .failed
    try await settle(panel)
    try click(panel, 350, 28)
    XCTAssertEqual(revealed, 2, "A recoverable file must still be reachable")
    model.resultURL = nil
    try await settle(panel)
    try click(panel, 375, 28)
    XCTAssertEqual(retried, 1)
    XCTAssertEqual(revealed, 2)
  }

  func testHomeKeepsExistingButtonsAndLongNetworkNameClearOfRecording() throws {
    let suite = "PulseRecordingHome.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let runtime = PulseRuntimeServices(environment: ["PULSE_DISABLE_LIVE_USAGE": "1"])
    let usage = UsageController(provider: InactiveSettingsProvider())
    let samples = NetworkSite.allCases.map {
      NetworkReading(
        site: $0, milliseconds: 12345,
        exit: $0 == .edge ? NetworkExit(trace: "ip=2001:db8::9\nloc=GS") : nil)
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    var home = HomeView(
      config: AppConfig(defaults: defaults, loginItemService: runtime.loginItemService),
      usage: usage, vipUsage: usage, deepSeekUsage: usage,
      deepSeekConfiguration: DeepSeekConfiguration(secretStore: runtime.secretStore),
      vipConfiguration: VIPConfiguration(secretStore: runtime.secretStore),
      localTasks: LocalTaskController(
        store: LocalTaskStore(fileURL: directory.appendingPathComponent("tasks.json"))),
      updates: makeInactiveUpdateController(defaults: defaults),
      pages: PopoverPageController(), onDeepSeekCredentialsChanged: {}, onVIPCredentialsChanged: {},
      onQuit: {},
      networkStatus: NetworkStatusController(
        snapshot: NetworkSnapshot(route: .direct, samples: samples)),
      clips: ClipController(
        defaults: defaults, support: directory, downloads: directory, live: false),
      quickCopy: QuickCopyController(
        fileURL: directory.appendingPathComponent("copy.json"), writeToClipboard: { _ in false }))
    var baseline = [String: CGRect]()
    var opened = 0
    for enabled in [false, true] {
      if enabled { home.onOpenRecording = { opened += 1 } }
      var frames = [String: CGRect]()
      let view = home.overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
        GeometryReader { proxy in
          RecordingToolbarFrames(frames: anchors.mapValues { proxy[$0] }) { frames = $0 }
        }.allowsHitTesting(false)
      }
      let host = NSHostingView(rootView: view)
      let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: HomeView.popoverSize),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.ignoresMouseEvents = true
      window.contentView = host
      window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
      window.orderFront(nil)
      defer { window.close() }
      host.layoutSubtreeIfNeeded()
      guard enabled else {
        baseline = frames
        XCTAssertNil(frames["openRecordingButton"])
        continue
      }
      for id in [
        "openSettingsButton", "openToolboxButton", "openQuickCopyButton",
        "focusTimerButton", "editRecordingButton",
      ] {
        XCTAssertEqual(try XCTUnwrap(frames[id]), try XCTUnwrap(baseline[id]), id)
      }
      let network = try XCTUnwrap(frames["networkStatusButton"])
      let record = try XCTUnwrap(frames["openRecordingButton"])
      let edit = try XCTUnwrap(frames["editRecordingButton"])
      XCTAssertGreaterThanOrEqual(network.minX, PulseDesignTokens.contentInset - 0.5)
      XCTAssertLessThan(network.maxX, record.minX)
      XCTAssertLessThan(record.maxX, edit.minX)
      XCTAssertEqual(record.size, edit.size)
      try click(window, record.midX, window.frame.height - record.midY)
      XCTAssertEqual(opened, 1)
    }
  }

  private func offscreen(_ model: RecordingPanelModel) -> RecordingPanel {
    let panel = RecordingPanel(model: model)
    panel.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    panel.ignoresMouseEvents = true
    panel.orderFront(nil)
    return panel
  }

  private func settle(_ panel: RecordingPanel) async throws {
    let host = try XCTUnwrap(panel.contentView)
    try await Task.sleep(for: .milliseconds(20))
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(host.bounds.size, host.fittingSize)
    XCTAssertEqual(panel.frame.width, 420)
  }

  private func click(_ panel: NSWindow, _ x: CGFloat, _ y: CGFloat) throws {
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      panel.sendEvent(
        try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
    }
  }
}

private struct RecordingToolbarFrames: NSViewRepresentable {
  let frames: [String: CGRect]
  let capture: ([String: CGRect]) -> Void

  func makeNSView(context: Context) -> NSView {
    capture(frames)
    return NSView()
  }

  func updateNSView(_ nsView: NSView, context: Context) { capture(frames) }
}

@MainActor
private final class OffscreenRecordingItem: RecordingStatusItem {
  let control: NSButton? = NSButton()
  var removals = 0
  func remove() { removals += 1 }
}
