import Carbon.HIToolbox
import Foundation

/// Register one key chord for the duration of a recording only. This doesn't
/// monitor key events in other apps or require input-monitoring permission.
@MainActor
final class RecordingStopShortcut {
  static let label = "⌃⌥⌘R"
  private let identifier = EventHotKeyID(signature: 0x5055_4C53, id: 49)
  private var key: EventHotKeyRef?
  private var handler: EventHandlerRef?
  private let stop: @MainActor () -> Void

  init(stop: @escaping @MainActor () -> Void) {
    self.stop = stop
  }

  func register() -> Bool {
    if key != nil { return true }
    var event = EventTypeSpec(
      eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    let installed = InstallEventHandler(
      GetApplicationEventTarget(),
      { _, event, context in
        guard let event, let context else { return OSStatus(eventNotHandledErr) }
        var pressed = EventHotKeyID()
        guard
          GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr
        else { return OSStatus(eventNotHandledErr) }
        let shortcut = Unmanaged<RecordingStopShortcut>.fromOpaque(context).takeUnretainedValue()
        return MainActor.assumeIsolated {
          guard pressed.signature == shortcut.identifier.signature,
            pressed.id == shortcut.identifier.id
          else { return OSStatus(eventNotHandledErr) }
          shortcut.stop()
          return noErr
        }
      }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    guard installed == noErr else { return false }
    guard
      RegisterEventHotKey(
        UInt32(kVK_ANSI_R), UInt32(cmdKey | optionKey | controlKey), identifier,
        GetApplicationEventTarget(), 0, &key) == noErr
    else {
      unregister()
      return false
    }
    return true
  }

  func unregister() {
    if let key { UnregisterEventHotKey(key) }
    if let handler { RemoveEventHandler(handler) }
    key = nil
    handler = nil
  }
}
