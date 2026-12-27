import AppKit

/// Transparent overlays never read the screen. Only one display owns a
/// selection. The recording toolbar returns after every overlay has closed.
@MainActor
final class RecordingRegionPicker {
  private var panels: [RecordingRegionPanel] = []

  func present(
    displays: [RecordingDisplayGeometry],
    select: @escaping (RecordingDisplayGeometry, RecordingRegion) -> Void,
    cancel: @escaping () -> Void
  ) {
    for display in displays {
      let panel = RecordingRegionPanel(display: display)
      panel.canvas.select = { select(display, $0) }
      panel.canvas.cancel = cancel
      panel.canvas.begin = { [weak self, weak panel] in
        for other in self?.panels ?? [] where other !== panel {
          other.canvas.reset()
        }
      }
      panels.append(panel)
      panel.orderFrontRegardless()
    }
    let cursor = NSEvent.mouseLocation
    let active = panels.first(where: { $0.frame.contains(cursor) }) ?? panels.first
    active?.makeKey()
  }

  func close() {
    for panel in panels {
      panel.orderOut(nil)
      panel.close()
    }
    panels.removeAll()
  }
}

private final class RecordingRegionPanel: NSPanel {
  let canvas: RecordingRegionCanvas

  override var canBecomeKey: Bool { true }
  override func performClose(_ sender: Any?) { canvas.cancel() }
  override func cancelOperation(_ sender: Any?) { canvas.cancel() }

  override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
    frameRect
  }

  init(display: RecordingDisplayGeometry) {
    canvas = RecordingRegionCanvas(display: display)
    super.init(
      contentRect: display.frame, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    isReleasedWhenClosed = false
    hidesOnDeactivate = false
    isOpaque = false
    backgroundColor = .clear
    hasShadow = false
    animationBehavior = .none
    level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
    collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    contentView = canvas
    setFrame(display.frame, display: false)
    makeFirstResponder(canvas)
  }
}

final class RecordingRegionCanvas: NSView {
  var begin: () -> Void = {}
  var cancel: () -> Void = {}
  var select: (RecordingRegion) -> Void = { _ in }

  private let display: RecordingDisplayGeometry
  private var editor = RecordingRegionEditor()
  private var lastSelection: CGRect?
  private let bar = NSVisualEffectView()
  private let hint = NSTextField(labelWithString: "")
  private let dimensions = NSTextField(labelWithString: "")
  private let done = NSButton(title: PulseLocalization.string("Done"), target: nil, action: nil)
  private var region: RecordingRegion? { RecordingRegion(selection: editor.selection, on: display) }

  init(display: RecordingDisplayGeometry) {
    self.display = display
    super.init(frame: CGRect(origin: .zero, size: display.frame.size))
    let cancelButton = NSButton(
      title: PulseLocalization.string("Cancel"), target: self, action: #selector(dismiss))
    cancelButton.keyEquivalent = "\u{1b}"
    done.target = self
    done.action = #selector(confirm)
    done.keyEquivalent = "\r"
    dimensions.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
    dimensions.alignment = .center
    hint.lineBreakMode = .byTruncatingTail
    hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    bar.material = .hudWindow
    bar.state = .active
    bar.wantsLayer = true
    bar.layer?.cornerRadius = 13
    bar.layer?.masksToBounds = true
    bar.appearance = NSAppearance(named: .vibrantDark)
    let controls = NSStackView(views: [hint, dimensions, cancelButton, done])
    controls.spacing = 12
    controls.translatesAutoresizingMaskIntoConstraints = false
    addSubview(bar)
    bar.addSubview(controls)
    NSLayoutConstraint.activate([
      controls.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 16),
      controls.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -12),
      controls.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
      dimensions.widthAnchor.constraint(equalToConstant: 104),
    ])
    reset()
  }

  required init?(coder: NSCoder) { nil }

  override var acceptsFirstResponder: Bool { true }
  override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

  override func resetCursorRects() {
    addCursorRect(bounds, cursor: .crosshair)
    addCursorRect(bar.frame, cursor: .arrow)
    let rect = localSelection
    guard !rect.isEmpty else { return }
    addCursorRect(rect, cursor: .openHand)
    for x in [rect.minX, rect.maxX] {
      addCursorRect(
        CGRect(x: x - 5, y: rect.minY, width: 10, height: rect.height), cursor: .resizeLeftRight)
    }
    for y in [rect.minY, rect.maxY] {
      addCursorRect(
        CGRect(x: rect.minX, y: y - 5, width: rect.width, height: 10), cursor: .resizeUpDown)
    }
  }

  private var localSelection: CGRect {
    editor.selection.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
  }

  override func draw(_ dirtyRect: NSRect) {
    let mask = NSBezierPath(rect: bounds)
    let rect = localSelection
    if !rect.isEmpty {
      mask.appendRect(rect)
      mask.windingRule = .evenOdd
    }
    NSColor.black.withAlphaComponent(0.42).setFill()
    mask.fill()
    guard !rect.isEmpty else { return }
    // A fully transparent hole in a borderless window can pass clicks through
    // to the app beneath it. Keep the interior draggable.
    NSColor.black.withAlphaComponent(0.01).setFill()
    rect.fill()
    let color: NSColor = region == nil ? .systemOrange : .white
    color.set()
    NSBezierPath(rect: rect).stroke()
    for x in [rect.minX, rect.midX, rect.maxX] {
      for y in [rect.minY, rect.midY, rect.maxY] where x != rect.midX || y != rect.midY {
        NSBezierPath(ovalIn: CGRect(x: x - 4, y: y - 4, width: 8, height: 8)).fill()
      }
    }
  }

  func reset() {
    editor = RecordingRegionEditor()
    refresh()
    window?.invalidateCursorRects(for: self)
  }

  private func refresh() {
    let region = region
    if let size = region?.pixelSize {
      hint.stringValue = PulseLocalization.string(
        "Move or resize the region, or drag outside to redraw")
      dimensions.stringValue = "\(Int(size.width)) × \(Int(size.height))"
    } else {
      dimensions.stringValue = ""
      if editor.selection.isEmpty {
        hint.stringValue = PulseLocalization.string("Drag to select a region on one screen")
      } else if !display.frame.contains(editor.selection) {
        hint.stringValue = PulseLocalization.string("Keep the entire region on one screen")
      } else {
        hint.stringValue = PulseLocalization.string("Select a larger region")
      }
    }
    done.isEnabled = region != nil
    let width = min(690, bounds.width - 24)
    let bottom = CGRect(x: bounds.midX - width / 2, y: 46, width: width, height: 50)
    let top = bottom.offsetBy(dx: 0, dy: bounds.height - 142)
    if editor.selection.isEmpty || bar.frame.isEmpty {
      bar.frame = bottom
    } else if bar.frame.intersects(localSelection.insetBy(dx: -12, dy: -12)) {
      let alternate = bar.frame == bottom ? top : bottom
      if !alternate.intersects(localSelection) { bar.frame = alternate }
    }
    // Limit redraws on large displays to the old and new outlines and crop.
    if let previous = lastSelection {
      for rect in [previous, localSelection] where !rect.isEmpty {
        setNeedsDisplay(rect.insetBy(dx: -5, dy: -5))
      }
    } else {
      needsDisplay = true
    }
    lastSelection = localSelection
  }

  override func mouseDown(with event: NSEvent) {
    guard let window else { return }
    window.makeKey()
    window.makeFirstResponder(self)
    beginDrag(at: window.convertPoint(toScreen: event.locationInWindow))
  }

  override func mouseDragged(with event: NSEvent) {
    guard let window else { return }
    drag(to: window.convertPoint(toScreen: event.locationInWindow))
  }

  override func mouseUp(with event: NSEvent) {
    mouseDragged(with: event)
    window?.invalidateCursorRects(for: self)
  }

  func beginDrag(at point: CGPoint) {
    begin()
    if region == nil { editor = RecordingRegionEditor() }
    editor.begin(at: point)
    refresh()
  }

  func drag(to point: CGPoint) {
    editor.update(to: point)
    refresh()
  }

  override func cancelOperation(_ sender: Any?) { dismiss() }
  @objc private func dismiss() { cancel() }

  @objc private func confirm() {
    guard let region else { return }
    select(region)
  }
}
