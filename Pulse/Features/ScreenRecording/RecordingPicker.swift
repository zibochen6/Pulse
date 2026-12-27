import AppKit
@preconcurrency import ScreenCaptureKit

enum RecordingPickerError: LocalizedError {
  case permission, unavailable, lostSource

  static func from(_ error: Error) -> Self {
    let nsError = error as NSError
    if nsError.domain == SCStreamErrorDomain
      && nsError.code == SCStreamError.Code.userDeclined.rawValue
    {
      return .permission
    }
    return .unavailable
  }

  var errorDescription: String? {
    switch self {
    case .permission:
      PulseLocalization.string(
        "Allow Pulse to record the screen in System Settings → Privacy & Security, then try again. You may need to reopen Pulse."
      )
    case .unavailable:
      PulseLocalization.string("Screen selection is unavailable. Try again.")
    case .lostSource:
      PulseLocalization.string(
        "The selected screen or window is no longer available. Choose again.")
    }
  }
}

@MainActor
final class RecordingPicker: RecordingPicking {
  private var current: RecordingPickerRequest?

  func pick(_ mode: RecordingMode) async throws -> RecordingSource? {
    guard !Task.isCancelled else { return nil }
    cancel()
    guard PulseRuntimeServices().permitsLiveAccess else { return nil }
    let request = RecordingPickerRequest()
    current = request
    return try await request.run {
      if #available(macOS 14.0, *), let selection = RecordingSystemSelection(mode) {
        RecordingSystemPicker(selection: selection, request: request).present()
      } else {
        request.loadChoices(mode)
      }
    }
  }

  func cancel() {
    current?.cancel()
    current = nil
  }
}

/// One continuation and one lifetime per choice, including time spent waiting
/// for macOS authorization. A callback cannot complete a later request.
@MainActor
final class RecordingPickerRequest {
  var close: (() -> Void)?
  private var continuation: CheckedContinuation<RecordingSource?, Error>?
  private(set) var active = true
  var pending: Bool { continuation != nil }

  func run(_ start: () -> Void) async throws -> RecordingSource? {
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.continuation = continuation
        if Task.isCancelled || !active {
          cancel()
        } else {
          start()
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in self?.cancel() }
    }
  }

  func fail(_ error: RecordingPickerError) {
    guard let continuation else { return }
    self.continuation = nil
    cancel()
    continuation.resume(throwing: error)
  }

  func cancel() {
    active = false
    let continuation = continuation
    self.continuation = nil
    dismiss()
    continuation?.resume(returning: nil)
  }

  private func dismiss() {
    let close = close
    self.close = nil
    close?()
  }

  func accept(_ source: RecordingSource, retainSystemPicker: Bool = false) {
    guard let continuation else { return }
    guard source.isValid() else { return fail(.lostSource) }
    self.continuation = nil
    if !retainSystemPicker { dismiss() }
    continuation.resume(returning: source)
  }
}

struct RecordingWindowIdentity {
  let id: CGWindowID
  let process: pid_t

  func matches(_ info: [[String: Any]]) -> Bool {
    info.contains {
      ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
        && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == process
    }
  }

  func exists() -> Bool {
    guard let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]]
    else {
      return false
    }
    return matches(info)
  }
}

@MainActor
extension RecordingDisplayGeometry {
  static var current: [Self] {
    NSScreen.screens.compactMap { screen in
      guard let id = identifier(for: screen) else { return nil }
      return Self(
        id: id, frame: screen.frame, scale: screen.backingScaleFactor,
        rotation: CGDisplayRotation(id))
    }
  }

  private static func identifier(for screen: NSScreen) -> CGDirectDisplayID? {
    (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
  }

  var name: String {
    let screens = NSScreen.screens
    guard let index = screens.firstIndex(where: { Self.identifier(for: $0) == id }) else {
      return PulseLocalization.string("Screen")
    }
    let name = screens[index].localizedName
    return screens.count > 1 ? "\(index + 1) · \(name)" : name
  }
}

@MainActor
extension RecordingPickerRequest {
  func windowSource(_ window: SCWindow, filter: SCContentFilter, pixels: CGSize) throws
    -> RecordingSource
  {
    guard let app = window.owningApplication else { throw RecordingPickerError.lostSource }
    let identity = RecordingWindowIdentity(id: window.windowID, process: app.processID)
    let name = [app.applicationName, window.title ?? ""].filter { !$0.isEmpty }.joined(
      separator: " · ")
    return RecordingSource(
      filter: filter, mode: .window, pixelSize: pixels, sourceRect: nil,
      name: name.isEmpty ? PulseLocalization.string("Window") : name,
      isValid: { [weak self] in self?.active == true && identity.exists() })
  }

  func displaySource(
    _ display: RecordingDisplayGeometry, filter: SCContentFilter, region: RecordingRegion? = nil
  ) -> RecordingSource {
    let name =
      region.map { "\(display.name) · \(Int($0.pixelSize.width)) × \(Int($0.pixelSize.height))" }
      ?? display.name
    return RecordingSource(
      filter: filter, mode: region == nil ? .display : .region,
      pixelSize: region?.pixelSize ?? display.pixelSize, sourceRect: region?.sourceRect, name: name,
      isValid: { [weak self] in
        self?.active == true && display.matches(RecordingDisplayGeometry.current)
      })
  }
}

/// Region selection always goes through the explicit cropping UI.
@available(macOS 14.0, *)
struct RecordingSystemSelection {
  let mode: RecordingMode
  let style: SCShareableContentStyle
  let configuration: SCContentSharingPickerConfiguration

  init?(_ mode: RecordingMode) {
    var config = SCContentSharingPickerConfiguration()
    switch mode {
    case .region: return nil
    case .display:
      style = .display
      config.allowedPickerModes = .singleDisplay
    case .window:
      style = .window
      config.allowedPickerModes = .singleWindow
    }
    config.allowsChangingSelectedContent = false
    configuration = config
    self.mode = mode
  }
}

/// The system owns authorization for this exact filter. Never reconstruct it
/// from a title, a display size or a new enumeration of shareable content.
@available(macOS 14.0, *)
@MainActor
private final class RecordingSystemPicker: NSObject, SCContentSharingPickerObserver {
  private let selection: RecordingSystemSelection
  private weak var request: RecordingPickerRequest?

  init(selection: RecordingSystemSelection, request: RecordingPickerRequest) {
    self.selection = selection
    self.request = request
  }

  func present() {
    guard let request else { return }
    let picker = SCContentSharingPicker.shared
    #if compiler(>=6.4)
      if #available(macOS 27.0, *), !picker.isAvailable {
        return request.fail(.unavailable)
      }
    #endif
    let previous = picker.defaultConfiguration
    let limit = picker.maximumStreamCount
    let wasActive = picker.isActive
    picker.defaultConfiguration = selection.configuration
    picker.maximumStreamCount = 1
    picker.add(self)
    // Preserve the authorization until the stream has stopped.
    request.close = { [self] in
      picker.remove(self)
      picker.isActive = wasActive
      picker.defaultConfiguration = previous
      picker.maximumStreamCount = limit
    }
    picker.isActive = true
    picker.present(using: selection.style)
  }

  nonisolated func contentSharingPicker(
    _ picker: SCContentSharingPicker, didCancelFor stream: SCStream?
  ) {
    guard stream == nil else { return }
    Task { @MainActor [weak self] in
      guard let request = self?.request, request.pending else { return }
      request.cancel()
    }
  }

  nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
    Task { @MainActor [weak self] in self?.request?.fail(.from(error)) }
  }

  nonisolated func contentSharingPicker(
    _ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?
  ) {
    guard stream == nil else { return }
    Task { @MainActor [weak self] in
      guard let self, let request, request.pending else { return }
      do {
        request.accept(try source(filter, request: request), retainSystemPicker: true)
      } catch {
        request.fail(.lostSource)
      }
    }
  }

  private func source(_ filter: SCContentFilter, request: RecordingPickerRequest) throws
    -> RecordingSource
  {
    let mode = selection.mode
    guard filter.style == selection.style else {
      throw RecordingPickerError.lostSource
    }
    #if compiler(>=6.4)
      if #available(macOS 27.0, *), filter.isMicrophoneEnabled {
        throw RecordingPickerError.lostSource
      }
    #endif
    let scale = CGFloat(filter.pointPixelScale)
    let pixels = CGSize(
      width: filter.contentRect.width * scale, height: filter.contentRect.height * scale)
    guard pixels.width.isFinite, pixels.height.isFinite, pixels.width > 0, pixels.height > 0 else {
      throw RecordingPickerError.lostSource
    }
    let layout = RecordingDisplayGeometry.current
    if #available(macOS 15.2, *) {
      if mode == .window {
        guard filter.includedWindows.count == 1, let window = filter.includedWindows.first else {
          throw RecordingPickerError.lostSource
        }
        return try request.windowSource(window, filter: filter, pixels: pixels)
      }
      guard filter.includedDisplays.count == 1, let id = filter.includedDisplays.first?.displayID,
        let display = layout.first(where: { $0.id == id })
      else { throw RecordingPickerError.lostSource }
      return request.displaySource(display, filter: filter)
    }
    // macOS 14–15.1 does not expose the selected IDs. Keep the opaque filter,
    // and invalidate a whole-screen selection on any layout change.
    return RecordingSource(
      filter: filter, mode: mode, pixelSize: pixels, sourceRect: nil,
      name: mode == .window
        ? PulseLocalization.string("Window") : PulseLocalization.string("Screen"),
      isValid: { [mode, weak request] in
        request?.active == true && (mode == .window || layout == RecordingDisplayGeometry.current)
      })
  }
}
