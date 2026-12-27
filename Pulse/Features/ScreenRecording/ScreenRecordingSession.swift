import AppKit
import Combine

/// AppKit integration is created only after an explicit Home action.
@MainActor
final class ScreenRecordingSession {
  let controller: ScreenRecordingController
  private let panel: RecordingPanelController
  private let status: RecordingStatusController
  private let shortcut: RecordingStopShortcut
  private var observers: Set<AnyCancellable> = []
  private var folderPanel: NSOpenPanel?
  private let onIdle: () -> Void

  init(defaults: UserDefaults, onIdle: @escaping () -> Void) {
    self.onIdle = onIdle
    let controller = ScreenRecordingController(defaults: defaults, picker: RecordingPicker()) {
      ScreenRecordingEngine()
    }
    self.controller = controller
    panel = RecordingPanelController(model: controller.model)
    status = RecordingStatusController(model: controller.model)
    shortcut = RecordingStopShortcut { [weak controller] in controller?.stop() }
    controller.present = { [weak self] in self?.present($0) }
    controller.selectFolder = { [weak self] directory in await self?.selectFolder(directory) }
    controller.showInFinder = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
  }

  var blocksAutomaticInstall: Bool { controller.model.phase != .idle }

  private func present(_ intent: ScreenRecordingController.Presentation) {
    let model = controller.model
    if model.phase == .recording {
      if model.stopShortcut == nil, shortcut.register() {
        model.stopShortcut = RecordingStopShortcut.label
      }
    } else if model.stopShortcut != nil {
      shortcut.unregister()
      model.stopShortcut = nil
    }
    status.update()
    if model.phase == .idle {
      observers.removeAll()
      folderPanel?.cancel(nil)
      onIdle()
    } else if observers.isEmpty {
      observeEnvironment()
    }

    switch intent {
    case .show:
      panel.show()
    case .hide:
      // Keep a stop control within reach if another app owns the shortcut.
      if model.phase == .recording && model.stopShortcut == nil && !panel.isVisible {
        panel.show()
      } else {
        panel.hide()
      }
    case .update: break
    }
  }

  private func selectFolder(_ current: URL) async -> URL? {
    let chooser = NSOpenPanel()
    chooser.title = PulseLocalization.string("Choose recording folder")
    chooser.prompt = PulseLocalization.string("Select folder")
    chooser.canChooseFiles = false
    chooser.canChooseDirectories = true
    chooser.canCreateDirectories = true
    chooser.allowsMultipleSelection = false
    chooser.directoryURL = current
    folderPanel = chooser
    defer { folderPanel = nil }
    NSApp.activate(ignoringOtherApps: true)
    return await chooser.begin() == .OK ? chooser.url : nil
  }

  private func observeEnvironment() {
    let workspace = NSWorkspace.shared.notificationCenter
    let lock = DistributedNotificationCenter.default().publisher(
      for: Notification.Name("com.apple.screenIsLocked"))
    Publishers.MergeMany(
      workspace.publisher(for: NSWorkspace.willSleepNotification),
      workspace.publisher(for: NSWorkspace.screensDidSleepNotification),
      workspace.publisher(for: NSWorkspace.sessionDidResignActiveNotification), lock
    )
    .receive(on: RunLoop.main)
    .sink { [weak self] _ in self?.controller.suspend() }
    .store(in: &observers)
    NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)
      .receive(on: RunLoop.main)
      .sink { [weak self] _ in self?.controller.validateSelection() }
      .store(in: &observers)
  }

  func prepareForExit() async -> Bool {
    guard controller.isBusy else { return true }
    if controller.model.phase != .saving {
      let alert = NSAlert()
      alert.messageText = PulseLocalization.string("Stop the recording before leaving Pulse?")
      alert.informativeText = PulseLocalization.string(
        "Pulse will finish saving the current recording before quitting or restarting.")
      alert.addButton(withTitle: PulseLocalization.string("Cancel"))
      alert.addButton(withTitle: PulseLocalization.string("Stop and Continue"))
      NSApp.activate(ignoringOtherApps: true)
      guard alert.runModal() == .alertSecondButtonReturn else { return false }
    }
    guard controller.model.phase != .failed else { return false }
    let ready = await controller.finishForExit()
    if !ready, controller.isBusy, !Task.isCancelled {
      let alert = NSAlert()
      alert.messageText = PulseLocalization.string("The recording is still being saved.")
      alert.informativeText = PulseLocalization.string(
        "Pulse stayed open to protect your video. Check the destination drive and try again.")
      alert.runModal()
    }
    return ready
  }
}
