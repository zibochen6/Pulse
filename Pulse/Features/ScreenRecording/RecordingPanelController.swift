import AppKit
import SwiftUI

/// Selection and recording outlive the floating panel. Closing it only asks
/// the session owner to cancel or dismiss the current presentation.
@MainActor
final class RecordingPanelController {
  private let panel: RecordingPanel

  init(model: RecordingPanelModel) {
    panel = RecordingPanel(model: model)
  }

  var isVisible: Bool { panel.isVisible }

  func show() {
    if !panel.isVisible {
      let screen =
        NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
      if let frame = screen?.visibleFrame {
        panel.setFrameOrigin(
          NSPoint(x: round(frame.midX - panel.frame.width / 2), y: frame.minY + 28))
      }
    }
    panel.focus.beginPresentation(with: NSApp.currentEvent)
    panel.makeKeyAndOrderFront(nil)
  }

  func hide() {
    panel.orderOut(nil)
    panel.focus.setKeyboardNavigation(false)
  }
}

final class RecordingPanel: NSPanel {
  let focus = PulsePopoverFocus()
  private let model: RecordingPanelModel

  init(model: RecordingPanelModel) {
    self.model = model
    super.init(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: true)
    title = PulseLocalization.string("Screen Recording")
    isReleasedWhenClosed = false
    isFloatingPanel = true
    level = .floating
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    hidesOnDeactivate = false
    isMovableByWindowBackground = true
    hasShadow = true
    isOpaque = false
    backgroundColor = .clear
    animationBehavior = .none
    let host = NSHostingView(
      rootView: RecordingPanelView(model: model).environment(\.pulsePopoverFocus, focus))
    contentView = host
    setContentSize(host.fittingSize)
  }

  override var canBecomeKey: Bool { true }

  // AppKit normally keeps a window's top edge still as SwiftUI changes its
  // fitting height. Keep this bottom toolbar's actions above the Dock instead.
  override func setFrame(_ rect: NSRect, display: Bool) {
    var proposed = rect
    if isVisible, rect.height != frame.height, rect.maxY == frame.maxY {
      proposed.origin.y = frame.minY
      if let visible = screen?.visibleFrame, visible.intersects(frame) {
        proposed.origin.y = max(visible.minY, min(proposed.minY, visible.maxY - proposed.height))
      }
    }
    super.setFrame(proposed, display: display)
  }

  override func sendEvent(_ event: NSEvent) {
    focus.handleInput(event)
    if event.type == .keyDown,
      event.keyCode == 53
        || (event.modifierFlags.contains(.command) && event.charactersIgnoringModifiers == "w")
    {
      if !event.isARepeat { model.cancel() }
      return
    }
    super.sendEvent(event)
  }

  override func cancelOperation(_ sender: Any?) { model.cancel() }
  override func performClose(_ sender: Any?) { model.cancel() }
}
