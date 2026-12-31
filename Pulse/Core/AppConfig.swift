import Combine
import Foundation
import UserNotifications

@MainActor
final class AppConfig: ObservableObject {
  static let defaultWindowTransparencyPercent = 25
  static let windowTransparencyRange = 0...50
  static let windowTransparencyStep = 5

  private enum Key {
    static let launchAtLoginRequested = "launchAtLoginRequested"
    static let resourceAlerts = "resourceAlerts"
    static let backgroundNetworkChecks = "backgroundNetworkChecks"
    static let showMenuBarLabel = "showMenuBarLabel"
    static let menuBarProvider = "menuBarProvider"
    static let vipBalanceEnabled = "vipBalanceEnabled"
    static let deepSeekBalanceEnabled = "deepSeekBalanceEnabled"
    static let antigravityEnabled = "antigravityEnabled"
    static let windowTransparencyPercent = "windowTransparencyPercent"
    static let focusVolumePercent = "focusVolumePercent"
    static let focusChime = "focusChime"
  }

  @Published private(set) var launchAtLoginRequested: Bool
  @Published private(set) var resourceAlerts: Bool
  @Published private(set) var resourceAlertsDenied = false
  @Published private(set) var requestingResourceAlerts = false
  @Published private(set) var backgroundNetworkChecks: Bool
  @Published private(set) var showMenuBarLabel: Bool
  @Published private(set) var menuBarProvider: MenuBarProvider
  @Published private(set) var vipBalanceEnabled: Bool
  @Published private(set) var deepSeekBalanceEnabled: Bool
  @Published private(set) var antigravityEnabled: Bool
  @Published private(set) var windowTransparencyPercent: Int
  @Published private(set) var focusVolumePercent: Int
  @Published private(set) var focusChime: FocusChime
  @Published private(set) var systemReducesTransparency = false
  @Published private(set) var loginItemStatus: LoginItemStatus
  @Published private(set) var loginItemError: String?

  private let defaults: UserDefaults
  private let loginItemService: any LoginItemManaging

  init(
    defaults: UserDefaults = .standard,
    loginItemService: any LoginItemManaging = SystemLoginItemService()
  ) {
    self.defaults = defaults
    self.loginItemService = loginItemService
    launchAtLoginRequested = defaults.bool(forKey: Key.launchAtLoginRequested)
    resourceAlerts = defaults.bool(forKey: Key.resourceAlerts)
    backgroundNetworkChecks = defaults.bool(forKey: Key.backgroundNetworkChecks)
    showMenuBarLabel = defaults.bool(forKey: Key.showMenuBarLabel)
    menuBarProvider =
      defaults.string(forKey: Key.menuBarProvider).flatMap(MenuBarProvider.init(rawValue:))
      ?? .codex
    vipBalanceEnabled = defaults.object(forKey: Key.vipBalanceEnabled) as? Bool ?? true
    deepSeekBalanceEnabled = defaults.object(forKey: Key.deepSeekBalanceEnabled) as? Bool ?? true
    antigravityEnabled = defaults.bool(forKey: Key.antigravityEnabled)
    windowTransparencyPercent = Self.normalizedTransparency(
      defaults.object(forKey: Key.windowTransparencyPercent) as? Int
        ?? Self.defaultWindowTransparencyPercent)
    focusVolumePercent = Self.normalizedVolume(
      defaults.object(forKey: Key.focusVolumePercent) as? Int ?? 35)
    focusChime =
      defaults.string(forKey: Key.focusChime).flatMap(FocusChime.init(rawValue:)) ?? .glass
    loginItemStatus = loginItemService.status
  }

  private static func normalizedVolume(_ percent: Int) -> Int {
    min(100, max(0, percent))
  }

  func setFocusVolumePercent(_ percent: Int) {
    let percent = Self.normalizedVolume(percent)
    guard percent != focusVolumePercent else { return }
    focusVolumePercent = percent
    defaults.set(percent, forKey: Key.focusVolumePercent)
  }

  func setFocusChime(_ chime: FocusChime) {
    guard chime != focusChime else { return }
    focusChime = chime
    defaults.set(chime.rawValue, forKey: Key.focusChime)
  }

  var effectiveWindowTransparencyPercent: Int {
    systemReducesTransparency ? 0 : windowTransparencyPercent
  }

  func setWindowTransparencyPercent(_ percent: Int) {
    let percent = Self.normalizedTransparency(percent)
    guard percent != windowTransparencyPercent else { return }
    windowTransparencyPercent = percent
    defaults.set(percent, forKey: Key.windowTransparencyPercent)
  }

  func setSystemReducesTransparency(_ enabled: Bool) {
    guard systemReducesTransparency != enabled else { return }
    systemReducesTransparency = enabled
  }

  private static func normalizedTransparency(_ value: Int) -> Int {
    let clamped = min(
      windowTransparencyRange.upperBound, max(windowTransparencyRange.lowerBound, value))
    let step = windowTransparencyStep
    return ((clamped + step / 2) / step) * step
  }

  func setResourceAlerts(
    _ enabled: Bool,
    authorize: @MainActor () async -> Bool = {
      guard PulseRuntimeServices().permitsLiveAccess else { return false }
      return (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert]))
        == true
    }
  ) async {
    guard !requestingResourceAlerts else { return }
    requestingResourceAlerts = true
    defer { requestingResourceAlerts = false }
    let granted = enabled ? await authorize() : false
    resourceAlertsDenied = enabled && !granted
    resourceAlerts = granted
    defaults.set(granted, forKey: Key.resourceAlerts)
  }

  func setBackgroundNetworkChecks(_ enabled: Bool) {
    guard backgroundNetworkChecks != enabled else { return }
    backgroundNetworkChecks = enabled
    defaults.set(enabled, forKey: Key.backgroundNetworkChecks)
  }

  func setShowMenuBarLabel(_ enabled: Bool) {
    showMenuBarLabel = enabled
    defaults.set(enabled, forKey: Key.showMenuBarLabel)
  }

  func setMenuBarProvider(_ provider: MenuBarProvider) {
    guard menuBarProvider != provider else { return }
    menuBarProvider = provider
    defaults.set(provider.rawValue, forKey: Key.menuBarProvider)
  }

  func setVIPBalanceEnabled(_ enabled: Bool) {
    guard vipBalanceEnabled != enabled else { return }
    vipBalanceEnabled = enabled
    defaults.set(enabled, forKey: Key.vipBalanceEnabled)
  }

  func setDeepSeekBalanceEnabled(_ enabled: Bool) {
    guard deepSeekBalanceEnabled != enabled else { return }
    deepSeekBalanceEnabled = enabled
    defaults.set(enabled, forKey: Key.deepSeekBalanceEnabled)
  }

  func setAntigravityEnabled(_ enabled: Bool) {
    guard antigravityEnabled != enabled else { return }
    antigravityEnabled = enabled
    defaults.set(enabled, forKey: Key.antigravityEnabled)
  }

  func setLaunchAtLogin(_ enabled: Bool) {
    launchAtLoginRequested = enabled
    defaults.set(enabled, forKey: Key.launchAtLoginRequested)
    loginItemError = nil

    do {
      let currentStatus = loginItemService.status
      // The user can also change Login Items in System Settings.
      if (enabled && currentStatus != .enabled) || (!enabled && currentStatus != .notRegistered) {
        try loginItemService.setEnabled(enabled)
      }
    } catch {
      loginItemError = PulseLocalization.format(
        "Could not update Login Items: %@", error.localizedDescription)
    }
    refreshLoginItemStatus()
  }

  func refreshLoginItemStatus() {
    loginItemStatus = loginItemService.status
    if (launchAtLoginRequested && loginItemStatus == .enabled)
      || (!launchAtLoginRequested && loginItemStatus == .notRegistered)
    {
      loginItemError = nil
    }
  }
}
