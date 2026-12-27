import AppKit
import ScreenCaptureKit
import XCTest

@testable import Pulse

@MainActor
final class RecordingPickerTests: XCTestCase {
  private let primary = RecordingDisplayGeometry(
    id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), scale: 2)
  private let portrait = RecordingDisplayGeometry(
    id: 2, frame: CGRect(x: -1080, y: -250, width: 1080, height: 1920), scale: 1)

  func testSystemPickerOnlyOffersOneSourceAndNoChanges() throws {
    guard #available(macOS 14.0, *) else { throw XCTSkip("Requires macOS 14") }
    let window = try XCTUnwrap(RecordingSystemSelection(.window))
    XCTAssertEqual(window.style, .window)
    XCTAssertEqual(window.configuration.allowedPickerModes, .singleWindow)
    XCTAssertFalse(window.configuration.allowsChangingSelectedContent)
    let display = try XCTUnwrap(RecordingSystemSelection(.display))
    XCTAssertEqual(display.style, .display)
    XCTAssertEqual(display.configuration.allowedPickerModes, .singleDisplay)
    XCTAssertFalse(display.configuration.allowsChangingSelectedContent)
    XCTAssertNil(RecordingSystemSelection(.region))
  }

  func testInertHostCannotRequestPermissionsOrPresentAnyPicker() async throws {
    try XCTSkipUnless(ProcessInfo.processInfo.environment["PULSE_DISABLE_LIVE_USAGE"] == "1")
    let picker = RecordingPicker()
    for mode in RecordingMode.allCases {
      let source = try await picker.pick(mode)
      XCTAssertNil(source)
      picker.cancel()
    }
  }

  func testRejectedPermissionIsDistinctFromAMissingSourceOrUnrelatedError() {
    let denial = NSError(
      domain: SCStreamErrorDomain, code: SCStreamError.Code.userDeclined.rawValue)
    XCTAssertEqual(RecordingPickerError.from(denial), .permission)
    XCTAssertEqual(
      RecordingPickerError.from(NSError(domain: "fixture", code: denial.code)), .unavailable)
    XCTAssertNotEqual(
      RecordingPickerError.permission.localizedDescription,
      RecordingPickerError.lostSource.localizedDescription)
  }

  func testWindowIdentitySurvivesMinimizationButNotReplacement() {
    let original = RecordingWindowIdentity(id: 17, process: 9)
    var metadata: [String: Any] = [
      kCGWindowNumber as String: NSNumber(value: 17),
      kCGWindowOwnerPID as String: NSNumber(value: 9),
      kCGWindowIsOnscreen as String: false,
    ]
    XCTAssertTrue(original.matches([metadata]))
    XCTAssertFalse(original.matches([]))
    metadata[kCGWindowOwnerPID as String] = NSNumber(value: 10)
    XCTAssertFalse(original.matches([metadata]))
    metadata[kCGWindowNumber as String] = NSNumber(value: 18)
    metadata[kCGWindowOwnerPID as String] = NSNumber(value: 9)
    XCTAssertFalse(original.matches([metadata]))
  }

  func testScreenIdentityIncludesPositionScaleAndHardwareID() {
    XCTAssertTrue(portrait.matches([primary, portrait]))
    XCTAssertFalse(portrait.matches([primary]))
    XCTAssertFalse(portrait.matches([.init(id: 3, frame: portrait.frame, scale: 1)]))
    XCTAssertFalse(portrait.matches([.init(id: 2, frame: portrait.frame, scale: 2)]))
    XCTAssertFalse(portrait.matches([.init(id: 2, frame: portrait.frame, scale: 1, rotation: 180)]))
    XCTAssertFalse(
      portrait.matches([.init(id: 2, frame: portrait.frame.offsetBy(dx: 0, dy: 10), scale: 1)]))
  }

  func testNegativeOriginPortraitScreenUsesItsOwnTopLeftAndScale() throws {
    let area = CGRect(x: -1060, y: 1040, width: 513, height: 603)
    let region = try XCTUnwrap(RecordingRegion(selection: area, on: portrait))
    XCTAssertEqual(region.sourceRect, CGRect(x: 20, y: 27, width: 512, height: 602))
    XCTAssertEqual(region.pixelSize, CGSize(width: 512, height: 602))
    XCTAssertNil(RecordingRegion(selection: area, on: primary))
  }

  func testRetinaRoundingOnlyRemovesPixelsFromSelectedEdges() throws {
    let area = CGRect(x: 14.1, y: 200.2, width: 100.8, height: 200.7)
    let region = try XCTUnwrap(RecordingRegion(selection: area, on: primary))
    XCTAssertEqual(region.sourceRect, CGRect(x: 14.5, y: 499.5, width: 100, height: 200))
    XCTAssertEqual(region.pixelSize, CGSize(width: 200, height: 400))
    let capture = region.sourceRect
    let restored = CGRect(
      x: capture.minX, y: primary.frame.maxY - capture.maxY,
      width: capture.width, height: capture.height)
    XCTAssertTrue(area.contains(restored))
  }

  func testRegionAtDisplayEdgesRemainsExplicit() throws {
    for screen in [primary, portrait] {
      let full = try XCTUnwrap(RecordingRegion(selection: screen.frame, on: screen))
      XCTAssertEqual(full.sourceRect, CGRect(origin: .zero, size: screen.frame.size))
      XCTAssertEqual(full.pixelSize, screen.pixelSize)
      let bottomRight = try XCTUnwrap(
        RecordingRegion(
          selection: CGRect(x: screen.frame.maxX - 32, y: screen.frame.minY, width: 32, height: 24),
          on: screen))
      XCTAssertEqual(bottomRight.sourceRect.maxX, screen.frame.width)
      XCTAssertEqual(bottomRight.sourceRect.maxY, screen.frame.height)
    }
  }

  func testInvalidOrCrossDisplaySelectionsCannotProduceACrop() {
    for area: CGRect in [
      .zero, .null, .infinite,
      CGRect(x: 1, y: 5, width: 6, height: 20),
      CGRect(x: 1, y: 5, width: 20, height: 6),
      CGRect(x: -10, y: 0, width: 100, height: 100),
      CGRect(x: 0, y: 0, width: 1440.01, height: 900),
      CGRect(x: 0, y: 880, width: 600, height: 21),
    ] {
      XCTAssertNil(RecordingRegion(selection: area, on: primary))
    }
    for scale: CGFloat in [0, -1, .nan, .infinity] {
      let invalid = RecordingDisplayGeometry(id: 1, frame: primary.frame, scale: scale)
      XCTAssertNil(RecordingRegion(selection: primary.frame, on: invalid))
    }
  }

  func testReverseDragMoveResizeAndRedraw() {
    var editor = RecordingRegionEditor()
    editor.begin(at: CGPoint(x: 400, y: 250))
    editor.update(to: CGPoint(x: 100, y: 100))
    XCTAssertEqual(editor.selection, CGRect(x: 100, y: 100, width: 300, height: 150))
    editor.begin(at: CGPoint(x: 180, y: 180))
    editor.update(to: CGPoint(x: 210, y: 220))
    XCTAssertEqual(editor.selection, CGRect(x: 130, y: 140, width: 300, height: 150))
    editor.begin(at: CGPoint(x: 430, y: 200))
    editor.update(to: CGPoint(x: 500, y: 280))
    XCTAssertEqual(editor.selection, CGRect(x: 130, y: 140, width: 370, height: 150))
    editor.begin(at: CGPoint(x: 130, y: 290))
    editor.update(to: CGPoint(x: 80, y: 320))
    XCTAssertEqual(editor.selection, CGRect(x: 80, y: 140, width: 420, height: 180))
    editor.begin(at: CGPoint(x: 600, y: 300))
    XCTAssertTrue(editor.selection.isEmpty)
    editor.update(to: CGPoint(x: 680, y: 350))
    XCTAssertEqual(editor.selection, CGRect(x: 600, y: 300, width: 80, height: 50))
  }

  func testCrossingEdgeInvalidatesOnlyUntilDraggedBackInside() {
    var editor = RecordingRegionEditor()
    editor.begin(at: CGPoint(x: 50, y: 200))
    editor.update(to: CGPoint(x: -20, y: 320))
    XCTAssertNil(RecordingRegion(selection: editor.selection, on: primary))
    editor.update(to: CGPoint(x: 0, y: 320))
    XCTAssertNotNil(RecordingRegion(selection: editor.selection, on: primary))
    editor.begin(at: CGPoint(x: 20, y: 240))
    editor.update(to: CGPoint(x: 18, y: 240))
    XCTAssertNil(RecordingRegion(selection: editor.selection, on: primary))
    editor.update(to: CGPoint(x: 38, y: 240))
    XCTAssertNotNil(RecordingRegion(selection: editor.selection, on: primary))
  }

  func testClickNearCornerDoesNotNudgeSelection() {
    var editor = RecordingRegionEditor()
    editor.begin(at: CGPoint(x: 20, y: 30))
    editor.update(to: CGPoint(x: 300, y: 220))
    let original = editor.selection
    let contact = CGPoint(x: 23, y: 216)
    editor.begin(at: contact)
    editor.update(to: contact)
    XCTAssertEqual(editor.selection, original)
    editor.update(to: CGPoint(x: 21, y: 219))
    XCTAssertEqual(editor.selection, CGRect(x: 18, y: 30, width: 282, height: 193))
  }

  func testOffscreenRegionControlsRequireAValidSelectionOnTheActiveDisplay() throws {
    let left = RecordingRegionCanvas(display: portrait)
    let right = RecordingRegionCanvas(display: primary)
    left.begin = { [weak right] in right?.reset() }
    right.begin = { [weak left] in left?.reset() }
    var confirmed: RecordingRegion?
    var cancellations = 0
    left.select = { confirmed = $0 }
    right.cancel = { cancellations += 1 }
    func done(_ view: NSView) throws -> NSButton {
      view.layoutSubtreeIfNeeded()
      let controls = view.subviews.flatMap(\.subviews).compactMap { $0 as? NSStackView }
      let buttons = controls.flatMap(\.arrangedSubviews).compactMap { $0 as? NSButton }
      let button = try XCTUnwrap(buttons.first { $0.keyEquivalent == "\r" })
      XCTAssertGreaterThan(button.frame.width, 0)
      return button
    }
    let leftButton = try done(left)
    let rightButton = try done(right)
    XCTAssertFalse(leftButton.isEnabled)
    left.beginDrag(at: CGPoint(x: -1080, y: 100))
    left.drag(to: CGPoint(x: 10, y: 400))
    XCTAssertFalse(leftButton.isEnabled)
    left.drag(to: CGPoint(x: -700, y: 400))
    XCTAssertTrue(leftButton.isEnabled)
    XCTAssertTrue(leftButton.sendAction(leftButton.action, to: leftButton.target))
    XCTAssertEqual(confirmed?.sourceRect, CGRect(x: 0, y: 1270, width: 380, height: 300))
    right.beginDrag(at: CGPoint(x: 40, y: 100))
    XCTAssertFalse(leftButton.isEnabled)
    right.drag(to: CGPoint(x: 240, y: 400))
    XCTAssertTrue(rightButton.isEnabled)
    right.cancelOperation(nil)
    XCTAssertEqual(cancellations, 1)
    XCTAssertNil(left.window)
    XCTAssertNil(right.window)
  }

  func testLegacyPanelConfirmsTheSelectedIndexOrCancelsWithoutBeingShown() throws {
    var selected: Int?
    var cancelled = false
    let panel = RecordingChoicePanel(
      title: "Fixture", items: ["1 · Fixture", "2 · Fixture"],
      select: { selected = $0 }, cancel: { cancelled = true })
    defer { panel.close() }
    let content = try XCTUnwrap(panel.contentView)
    let popup = try XCTUnwrap(content.subviews.compactMap { $0 as? NSPopUpButton }.first)
    popup.selectItem(at: 1)
    let buttons = content.subviews.compactMap { $0 as? NSStackView }.flatMap(\.arrangedSubviews)
    let done = try XCTUnwrap(
      buttons.compactMap { $0 as? NSButton }.first { $0.keyEquivalent == "\r" })
    XCTAssertTrue(done.sendAction(done.action, to: done.target))
    XCTAssertEqual(selected, 1)
    XCTAssertFalse(cancelled)
    panel.performClose(nil)
    XCTAssertTrue(cancelled)
    XCTAssertFalse(panel.isVisible)
  }

  func testCancellationClosesOnceAndLateFailuresNeverReachNextRequest() async throws {
    let old = RecordingPickerRequest()
    var closes = 0
    let source = try await old.run {
      old.close = {
        closes += 1
        old.cancel()
      }
      old.cancel()
      old.cancel()
    }
    XCTAssertNil(source)
    XCTAssertEqual(closes, 1)
    let next = RecordingPickerRequest()
    let result = try await next.run {
      old.fail(.permission)
      XCTAssertTrue(next.pending)
      next.cancel()
    }
    XCTAssertNil(result)
    XCTAssertFalse(old.active)
    XCTAssertFalse(next.active)
  }

  func testTaskCancellationResumesPendingAuthorization() async throws {
    let request = RecordingPickerRequest()
    let selection = Task { @MainActor in
      try await request.run {
        XCTAssertTrue(request.pending)
        withUnsafeCurrentTask { $0?.cancel() }
      }
    }
    let result = try await selection.value
    XCTAssertNil(result)
    XCTAssertFalse(request.pending)
    XCTAssertFalse(request.active)
  }

  func testLostSourceClosesOnceWithoutSubstitution() async {
    let request = RecordingPickerRequest()
    var closes = 0
    do {
      _ = try await request.run {
        request.close = { closes += 1 }
        request.fail(.lostSource)
        request.fail(.permission)
      }
      XCTFail("Expected missing source error")
    } catch {
      XCTAssertEqual(error as? RecordingPickerError, .lostSource)
    }
    request.cancel()
    XCTAssertEqual(closes, 1)
    XCTAssertFalse(request.pending)
  }
}
