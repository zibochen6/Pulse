import AppKit
import Combine
import SwiftUI

@MainActor
final class ToolboxWindowController: NSWindowController, NSWindowDelegate {
  static let contentSize = NSSize(width: 720, height: 520)

  private(set) var isOpen = false
  var onOpenChanged: ((Bool) -> Void)?

  private let focus = PulsePopoverFocus()
  private var inputMonitor: Any?
  private var appearanceSubscription: AnyCancellable?
  private var pinSubscription: AnyCancellable?

  init<Content: View>(
    config: AppConfig? = nil, presentation: ToolboxPresentation, rootView: Content
  ) {
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: Self.contentSize),
      styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
      backing: .buffered, defer: false)
    window.title = PulseLocalization.string("Pulse Toolbox")
    window.titlebarAppearsTransparent = true
    window.isReleasedWhenClosed = false
    super.init(window: window)

    let content = rootView.frame(maxWidth: .infinity, maxHeight: .infinity)
      .environment(\.pulsePopoverFocus, focus)
    let hostingController = NSHostingController(
      rootView: content
        .environment(\.pulseHasNativeBackdrop, config != nil)
        .environment(\.pulseHasWindowTitlebar, true)
        .background {
          if let config { ToolboxWindowBackdrop(config: config).ignoresSafeArea() }
        })
    hostingController.sizingOptions = []
    window.contentViewController = hostingController
    window.setContentSize(Self.contentSize)
    window.center()
    window.delegate = self

    if let config {
      let originalBackground = window.backgroundColor
      let wasOpaque = window.isOpaque
      appearanceSubscription = config.$windowTransparencyPercent
        .combineLatest(config.$systemReducesTransparency)
        .map { percent, reducesTransparency in percent > 0 && !reducesTransparency }
        .removeDuplicates()
        .sink { [weak window] usesGlass in
          window?.backgroundColor = usesGlass ? .clear : originalBackground
          window?.isOpaque = usesGlass ? false : wasOpaque
        }
    }

    pinSubscription = presentation.$isPinnedOnTop
      .sink { [weak self] pinned in
        self?.applyPinState(pinned)
      }
  }

  required init?(coder: NSCoder) { nil }

  func prepareToOpen() {
    isOpen = true
    onOpenChanged?(true)
  }

  func open() {
    prepareToOpen()
    focus.beginPresentation(with: NSApp.currentEvent)
    if inputMonitor == nil {
      inputMonitor = NSEvent.addLocalMonitorForEvents(
        matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
      ) { [weak self] event in
        MainActor.assumeIsolated {
          if let self, let window = self.window, event.window === window {
            self.focus.handleInput(event)
          }
        }
        return event
      }
    }
    NSApp.activate(ignoringOtherApps: true)
    showWindow(nil)
    window?.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    if let inputMonitor {
      NSEvent.removeMonitor(inputMonitor)
      self.inputMonitor = nil
    }
    focus.setKeyboardNavigation(false)
    window?.endEditing(for: nil)
    isOpen = false
    onOpenChanged?(false)
  }

  private func applyPinState(_ pinned: Bool) {
    guard let window else { return }
    window.level = pinned ? .floating : .normal
    if pinned {
      window.collectionBehavior.insert(.moveToActiveSpace)
    } else {
      window.collectionBehavior.remove(.moveToActiveSpace)
    }
  }
}

private struct ToolboxWindowBackdrop: View {
  @ObservedObject var config: AppConfig

  var body: some View {
    ToolboxVisualEffect(isVisible: config.effectiveWindowTransparencyPercent > 0)
      .equatable()
      .accessibilityHidden(true)
      .allowsHitTesting(false)
  }
}

private struct ToolboxVisualEffect: NSViewRepresentable, Equatable {
  let isVisible: Bool

  func makeNSView(context: Context) -> NSVisualEffectView {
    let view = NSVisualEffectView()
    view.material = .sidebar
    view.blendingMode = .behindWindow
    view.state = .active
    view.isHidden = !isVisible
    return view
  }

  func updateNSView(_ view: NSVisualEffectView, context: Context) {
    if view.isHidden == isVisible { view.isHidden = !isVisible }
  }
}
