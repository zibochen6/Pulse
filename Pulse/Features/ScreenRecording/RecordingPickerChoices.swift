import AppKit
@preconcurrency import ScreenCaptureKit

/// Region selection and macOS 13 need full screen-recording authorization.
/// Ask the framework only on this path, after an explicit user action.
@MainActor
extension RecordingPickerRequest {
  func loadChoices(_ mode: RecordingMode) {
    let task = Task { [weak self] in
      guard !Task.isCancelled, self?.pending == true else { return }
      do {
        let content = try await SCShareableContent.excludingDesktopWindows(
          true, onScreenWindowsOnly: true)
        guard let self, pending else { return }
        presentChoices(mode, content: content)
      } catch {
        self?.fail(.from(error))
      }
    }
    close = { task.cancel() }
  }

  private func presentChoices(_ mode: RecordingMode, content: SCShareableContent) {
    let layout = RecordingDisplayGeometry.current
    let displays = layout.filter { screen in
      content.displays.contains {
        $0.displayID == screen.id && $0.frame.size == screen.frame.size
      }
    }
    guard !displays.isEmpty else { return fail(.unavailable) }
    let cancel: () -> Void = { [weak self] in self?.cancel() }
    let dismiss: () -> Void
    switch mode {
    case .region:
      let overlays = RecordingRegionPicker()
      dismiss = { overlays.close() }
      overlays.present(
        displays: displays,
        select: { [weak self, available = content.displays] screen, region in
          self?.selectDisplay(screen, from: available, region: region)
        },
        cancel: cancel)
    case .display:
      let panel = RecordingChoicePanel(
        title: PulseLocalization.string("Choose a screen"), items: displays.map(\.name),
        select: { [weak self, available = content.displays] index in
          self?.selectDisplay(displays[index], from: available, region: nil)
        }, cancel: cancel)
      dismiss = { panel.close() }
      panel.present()
    case .window:
      let windows = content.windows.filter {
        $0.windowLayer == 0 && $0.isOnScreen && $0.owningApplication != nil && !$0.frame.isEmpty
      }
      guard !windows.isEmpty else { return fail(.unavailable) }
      let titles = windows.enumerated().map { index, window in
        // NSPopUpButton deduplicates titles. Always distinguish identical windows.
        ["\(index + 1)", window.owningApplication?.applicationName ?? "", window.title ?? ""]
          .filter { !$0.isEmpty }.joined(separator: " · ")
      }
      let panel = RecordingChoicePanel(
        title: PulseLocalization.string("Choose a window"), items: titles,
        select: { [weak self] index in self?.selectWindow(windows[index], displays: displays) },
        cancel: cancel)
      dismiss = { panel.close() }
      panel.present()
    }
    let observer = NotificationCenter.default.addObserver(
      forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        if RecordingDisplayGeometry.current != layout { self?.fail(.lostSource) }
      }
    }
    close = {
      NotificationCenter.default.removeObserver(observer)
      dismiss()
    }
  }

  private func selectDisplay(
    _ screen: RecordingDisplayGeometry, from available: [SCDisplay], region: RecordingRegion?
  ) {
    guard let display = available.first(where: { $0.displayID == screen.id }) else {
      return fail(.lostSource)
    }
    let filter = SCContentFilter(display: display, excludingWindows: [])
    if #available(macOS 14.0, *), region != nil {
      guard filter.contentRect.size == screen.frame.size,
        CGFloat(filter.pointPixelScale) == screen.scale
      else { return fail(.lostSource) }
    }
    accept(displaySource(screen, filter: filter, region: region))
  }

  private func selectWindow(_ window: SCWindow, displays: [RecordingDisplayGeometry]) {
    // Window frames use Quartz coordinates. Choose a backing scale by overlap
    // only for the output resolution. The filter always binds to this window.
    func overlap(_ display: RecordingDisplayGeometry) -> CGFloat {
      let rect = CGDisplayBounds(display.id).intersection(window.frame)
      return rect.width * rect.height
    }
    guard let display = displays.max(by: { overlap($0) < overlap($1) }), overlap(display) > 0 else {
      return fail(.lostSource)
    }
    let size = CGSize(
      width: window.frame.width * display.scale, height: window.frame.height * display.scale)
    do {
      accept(
        try windowSource(
          window, filter: SCContentFilter(desktopIndependentWindow: window), pixels: size))
    } catch {
      fail(.lostSource)
    }
  }
}

final class RecordingChoicePanel: NSPanel {
  private let popup = NSPopUpButton(frame: .zero, pullsDown: false)
  private let select: (Int) -> Void
  private let cancel: () -> Void

  init(
    title: String, items: [String], select: @escaping (Int) -> Void, cancel: @escaping () -> Void
  ) {
    self.select = select
    self.cancel = cancel
    super.init(
      contentRect: CGRect(x: 0, y: 0, width: 420, height: 110),
      styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: false)
    self.title = title
    isReleasedWhenClosed = false
    isFloatingPanel = true
    collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    hidesOnDeactivate = false
    animationBehavior = .none
    popup.addItems(withTitles: items)
    popup.setAccessibilityLabel(title)
    popup.frame = CGRect(x: 16, y: 58, width: 388, height: 32)
    contentView?.addSubview(popup)
    let cancelButton = NSButton(
      title: PulseLocalization.string("Cancel"), target: self, action: #selector(dismiss))
    let confirmButton = NSButton(
      title: PulseLocalization.string("Done"), target: self, action: #selector(confirm))
    cancelButton.keyEquivalent = "\u{1b}"
    confirmButton.keyEquivalent = "\r"
    let buttons = NSStackView(views: [cancelButton, confirmButton])
    let size = buttons.fittingSize
    buttons.frame = CGRect(x: 402 - size.width, y: 14, width: size.width, height: size.height)
    contentView?.addSubview(buttons)
  }

  func present() {
    center()
    makeKeyAndOrderFront(nil)
    makeFirstResponder(popup)
  }

  override func performClose(_ sender: Any?) { dismiss() }
  override func cancelOperation(_ sender: Any?) { dismiss() }
  @objc private func dismiss() { cancel() }

  @objc private func confirm() {
    let index = popup.indexOfSelectedItem
    guard index >= 0, index < popup.numberOfItems else { return }
    select(index)
  }
}
