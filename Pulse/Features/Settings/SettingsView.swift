import AppKit
import SwiftUI

struct SettingsView: View {
  @ObservedObject var config: AppConfig
  @Environment(\.pulseHasNativeBackdrop) private var hasNativeBackdrop
  @Environment(\.pulseHasWindowTitlebar) private var hasWindowTitlebar
  @Environment(\.pulseReduceMotion) private var reduceMotion
  @ObservedObject var deepSeekConfiguration: DeepSeekConfiguration
  @ObservedObject var vipConfiguration: VIPConfiguration
  @ObservedObject var localTasks: LocalTaskController
  @ObservedObject var updates: UpdateController
  @ObservedObject var usage: UsageController
  @ObservedObject var vipUsage: UsageController
  @ObservedObject var deepSeekUsage: UsageController
  @ObservedObject var antigravityUsage: UsageController
  @ObservedObject var presentation: SettingsPresentation
  @ObservedObject var localPresentation: LocalTaskPresentation
  let onDeepSeekCredentialsChanged: () -> Void
  let onVIPCredentialsChanged: () -> Void
  let onQuit: () -> Void
  let onRestartRequested: () -> Void
  let onReturnToDraft: () -> Void
  var onTaskEditingChanged: (Bool) -> Void
  var clips: ClipController?
  var todayBridge: TodayTaskBridge?
  var diaryLog: TaskDiaryLogController?
  private let focusAudio: FocusAudioController
  @StateObject private var editing = PulseEditingRegistry()

  init(
    config: AppConfig, deepSeekConfiguration: DeepSeekConfiguration,
    vipConfiguration: VIPConfiguration, localTasks: LocalTaskController,
    updates: UpdateController, destination: SettingsDestination? = nil,
    onBack: @escaping () -> Void = {},
    onDeepSeekCredentialsChanged: @escaping () -> Void,
    onVIPCredentialsChanged: @escaping () -> Void, onQuit: @escaping () -> Void,
    onTaskEditingChanged: @escaping (Bool) -> Void = { _ in },
    usage: UsageController? = nil, vipUsage: UsageController? = nil,
    deepSeekUsage: UsageController? = nil, antigravityUsage: UsageController? = nil,
    presentation: SettingsPresentation? = nil,
    localPresentation: LocalTaskPresentation? = nil,
    onRestartRequested: @escaping () -> Void = {},
    onReturnToDraft: @escaping () -> Void = {},
    clips: ClipController? = nil, todayBridge: TodayTaskBridge? = nil,
    diaryLog: TaskDiaryLogController? = nil,
    focusAudio: FocusAudioController? = nil
  ) {
    self.config = config
    self.deepSeekConfiguration = deepSeekConfiguration
    self.vipConfiguration = vipConfiguration
    self.localTasks = localTasks
    self.updates = updates
    self.usage = usage ?? UsageController(provider: InactiveSettingsProvider())
    self.vipUsage = vipUsage ?? UsageController(provider: InactiveSettingsProvider())
    self.deepSeekUsage = deepSeekUsage ?? UsageController(provider: InactiveSettingsProvider())
    self.antigravityUsage =
      antigravityUsage ?? UsageController(provider: InactiveSettingsProvider())
    self.presentation = presentation ?? SettingsPresentation(destination: destination ?? .general)
    self.localPresentation = localPresentation ?? LocalTaskPresentation()
    self.onDeepSeekCredentialsChanged = onDeepSeekCredentialsChanged
    self.onVIPCredentialsChanged = onVIPCredentialsChanged
    self.onQuit = onQuit
    self.onTaskEditingChanged = onTaskEditingChanged
    self.onRestartRequested = onRestartRequested
    self.onReturnToDraft = onReturnToDraft
    self.clips = clips
    self.todayBridge = todayBridge
    self.diaryLog = diaryLog
    self.focusAudio = focusAudio ?? FocusAudioController(config: config, live: false)
  }

  var body: some View {
    let paperOpacity = PulseDesignTokens.paperOpacity(
      transparencyPercent: hasNativeBackdrop ? config.effectiveWindowTransparencyPercent : 0)
    HStack(spacing: 0) {
      sidebar
      Rectangle().fill(PulseDesignTokens.border).frame(width: 1)
      PopoverContentTransition(page: presentation.destination) {
        categoryContent(for: presentation.destination)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay(alignment: .top) {
      if hasWindowTitlebar {
        Rectangle().fill(PulseDesignTokens.border.opacity(0.65)).frame(height: 1)
      }
    }
    .background(
      PulseDesignTokens.background.opacity(paperOpacity), ignoresSafeAreaEdges: .all
    )
    .environment(\.pulsePaperOpacity, paperOpacity)
    .foregroundStyle(PulseDesignTokens.ink)
    .tint(PulseDesignTokens.accent)
    .onAppear {
      config.refreshLoginItemStatus()
      vipConfiguration.refresh()
      deepSeekConfiguration.refresh()
      Task { await localTasks.refresh() }
    }
    .onChange(of: editing.isEditing) { onTaskEditingChanged($0) }
    .onDisappear {
      editing.clear()
      onTaskEditingChanged(false)
    }
  }

  private func categoryContent(for destination: SettingsDestination) -> some View {
    let revealRequest = presentation.revealRequest
    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(destination.title)
          .font(.system(size: PulseDesignTokens.displayTitle, weight: .bold))
          .tracking(-0.6)
          .accessibilityAddTraits(.isHeader)
        Text(subtitle(for: destination)).font(.system(size: 13))
          .foregroundStyle(PulseDesignTokens.muted)
          .fixedSize(horizontal: false, vertical: true)
        Rectangle().fill(PulseDesignTokens.border).frame(height: 1)
          .padding(.top, 6)
      }
      .padding(24)
      if destination == .tasks {
        tasksContent.padding(.horizontal, 24).padding(.bottom, 24)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            Group {
              switch destination {
              case .clips:
                if let clips { settingsCard { ClipSettingsView(clips: clips) } }
              case .general: generalContent
              case .providers: providerContent
              case .tasks: tasksContent
              case .updates: updatesContent
              case .about: aboutContent
              }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24).padding(.bottom, 24)
          }
          .task(id: revealRequest) {
            guard destination == .providers else { return }
            await Task.yield()
            guard !Task.isCancelled, presentation.revealRequest == revealRequest,
              presentation.destination == destination, let provider = presentation.focusedProvider
            else { return }
            proxy.scrollTo(provider, anchor: .top)
          }
        }
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .foregroundStyle(PulseDesignTokens.ink)
  }

  private var sidebar: some View {
    VStack(spacing: 7) {
      PulseBrandMark(size: 42).padding(.bottom, hasWindowTitlebar ? 5 : 9)
      ForEach(SettingsDestination.allCases) { destination in
        let selected = presentation.destination == destination
        Button {
          presentation.destination = destination
        } label: {
          VStack(spacing: 3) {
            Image(systemName: destination.symbol)
              .font(.system(size: 16, weight: .medium))
              .foregroundStyle(PulseDesignTokens.ink)
              .frame(width: 36, height: 36)
              .background(
                selected ? PulseDesignTokens.selectedFill : PulseDesignTokens.secondarySurface,
                in: Circle()
              )
              .animation(reduceMotion ? nil : PulseDesignTokens.hoverAnimation, value: selected)
              .accessibilityHidden(true)
            Text(destination.title)
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(selected ? PulseDesignTokens.ink : PulseDesignTokens.muted)
              .multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(PulseSidebarButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("settingsCategory.\(destination.rawValue)")
      }
      Spacer()
      Button("Quit Pulse", action: onQuit)
        .buttonStyle(.borderless).font(.system(size: 12))
        .padding(.vertical, 8).accessibilityIdentifier("quitPulseButton")
    }
    .padding(.horizontal, 8).padding(.vertical, hasWindowTitlebar ? 12 : 18).frame(width: 108)
  }

  private func subtitle(for destination: SettingsDestination) -> String {
    switch destination {
    case .clips: PulseLocalization.string("These settings apply to the next recording.")
    case .general: PulseLocalization.string("Make Pulse feel at home on your Mac.")
    case .providers: PulseLocalization.string("Your services, connected on your terms.")
    case .tasks: PulseLocalization.string("A clear place for every thought.")
    case .updates: PulseLocalization.string("Keep your daily companion up to date.")
    case .about: PulseLocalization.string("AI usage and everyday tasks, quietly together.")
    }
  }

  private var generalContent: some View {
    VStack(alignment: .leading, spacing: 16) {
      appearanceCard
      settingsCard { FocusSoundSettings(config: config, audio: focusAudio) }
      settingsCard {
        VStack(alignment: .leading, spacing: 16) {
          preferenceRow(
            "Launch at login", detail: "Keep Pulse ready when you start your day.",
            binding: Binding(
              get: { config.launchAtLoginRequested }, set: { config.setLaunchAtLogin($0) }))
          if config.launchAtLoginRequested {
            Text(loginItemMessage).font(.system(size: 12)).foregroundStyle(.secondary)
            if config.loginItemStatus == .requiresApproval {
              Button("Open Login Items settings") {
                if let url = URL(
                  string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
                {
                  NSWorkspace.shared.open(url)
                }
              }.buttonStyle(PulseActionButtonStyle())
            }
          }
          if let error = config.loginItemError {
            Text(error).font(.system(size: 12)).foregroundStyle(PulseDesignTokens.destructive)
          }
          Divider()
          menuBarProviderRow
          Divider()
          preferenceRow(
            "Show Pulse name in menu bar",
            detail: "Display the name beside your menu bar usage.",
            binding: Binding(
              get: { config.showMenuBarLabel }, set: { config.setShowMenuBarLabel($0) }))
          Divider()
          preferenceRow(
            "Background network checks",
            detail:
              "Check about once a minute, less often when idle. Reuse recent Longmao Guard results when available.",
            binding: Binding(
              get: { config.backgroundNetworkChecks },
              set: { config.setBackgroundNetworkChecks($0) }))
          Divider()
          preferenceRow(
            "Resource alerts",
            detail: "Notify me after one minute of high CPU use or critical memory pressure.",
            binding: Binding(
              get: { config.resourceAlerts },
              set: { enabled in Task { await config.setResourceAlerts(enabled) } })
          )
          .disabled(config.requestingResourceAlerts)
          if config.resourceAlertsDenied {
            Text("Allow notifications for Pulse in System Settings to receive resource alerts.")
              .font(.system(size: 12)).foregroundStyle(PulseDesignTokens.destructive)
          }
        }
      }
      Text("Appearance, language and reduced motion follow your Mac’s settings.")
        .font(.system(size: 12)).foregroundStyle(.secondary)
    }
  }

  private var appearanceCard: some View {
    settingsCard {
      Text("Appearance").font(.system(size: PulseDesignTokens.label, weight: .semibold))
        .accessibilityAddTraits(.isHeader)
      Slider(
        value: Binding(
          get: { Double(config.windowTransparencyPercent) },
          set: { config.setWindowTransparencyPercent(Int($0.rounded())) }),
        in: Double(
          AppConfig.windowTransparencyRange.lowerBound)...Double(
            AppConfig.windowTransparencyRange.upperBound),
        step: Double(AppConfig.windowTransparencyStep)
      ) {
        Text("Background transparency")
      } minimumValueLabel: {
        Text(0.0, format: .percent)
      } maximumValueLabel: {
        Text(Double(AppConfig.windowTransparencyRange.upperBound) / 100, format: .percent)
      }
      .disabled(config.systemReducesTransparency)
      .accessibilityValue(
        Text(Double(config.windowTransparencyPercent) / 100, format: .percent)
      )
      .accessibilityIdentifier("windowTransparencySlider")
      HStack {
        Text(
          LocalizedStringKey(
            config.systemReducesTransparency
              ? "Your Mac is reducing transparency."
              : "Applies to the menu bar panel and Settings.")
        )
        .foregroundStyle(PulseDesignTokens.muted)
        .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 8)
        Text(Double(config.windowTransparencyPercent) / 100, format: .percent)
          .monospacedDigit()
          .accessibilityHidden(true)
      }
      .font(.system(size: PulseDesignTokens.caption))
    }
  }

  private var providerContent: some View {
    let codexConnection = ProviderConnectionState.resolve(hasCredential: true, state: usage.state)
    return VStack(alignment: .leading, spacing: 12) {
      settingsCard {
        HStack(spacing: 12) {
          CodexProviderIcon(size: 26)
          VStack(alignment: .leading, spacing: 4) {
            Text("Codex").font(.system(size: 15, weight: .semibold))
            Text(codexConnection.title)
              .font(.system(size: 12)).foregroundStyle(.secondary)
              .pulseContentFeedback(codexConnection)
          }
          Spacer()
          connectionCheckButton(usage)
        }
        Text("Uses the Codex account signed in on this Mac. No API key needed.")
          .font(.system(size: 12)).foregroundStyle(.secondary)
        if case .failure(let message) = usage.state {
          Text(message).font(.system(size: 12)).foregroundStyle(PulseDesignTokens.warning)
        } else if case .unavailable(let message) = usage.state {
          Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
        }
      }
      .id(ProviderID.codex)
      ProviderCredentialForm(
        configuration: vipConfiguration, usage: vipUsage, presentation: presentation,
        provider: .vip, fieldIdentifier: "vipAPIKeyField", actionIdentifier: "VIP",
        showBalance: Binding(
          get: { config.vipBalanceEnabled }, set: config.setVIPBalanceEnabled),
        onCredentialsChanged: onVIPCredentialsChanged,
        onEditingChanged: { editing.set(source: "vipAPIKeyField", editing: $0) }
      ) { VIPProviderIcon(size: 26) }
      .id(ProviderID.vip)
      ProviderCredentialForm(
        configuration: deepSeekConfiguration, usage: deepSeekUsage, presentation: presentation,
        provider: .deepSeek, fieldIdentifier: "deepSeekAPIKeyField", actionIdentifier: "DeepSeek",
        showBalance: Binding(
          get: { config.deepSeekBalanceEnabled }, set: config.setDeepSeekBalanceEnabled),
        onCredentialsChanged: onDeepSeekCredentialsChanged,
        onEditingChanged: { editing.set(source: "deepSeekAPIKeyField", editing: $0) }
      ) { DeepSeekProviderIcon(size: 26) }
      .id(ProviderID.deepSeek)
      antigravitySettings
        .id(ProviderID.antigravity)
    }
  }

  private var antigravitySettings: some View {
    let connection = ProviderConnectionState.resolve(
      hasCredential: config.antigravityEnabled, state: antigravityUsage.state)
    return settingsCard {
      HStack(spacing: 12) {
        AntigravityProviderIcon(size: 26)
        VStack(alignment: .leading, spacing: 4) {
          Text("Gemini · Antigravity").font(.system(size: 15, weight: .semibold))
          Text(connection.title).font(.system(size: 12)).foregroundStyle(.secondary)
            .pulseContentFeedback(connection)
        }
        Spacer()
        if config.antigravityEnabled {
          connectionCheckButton(antigravityUsage)
            .accessibilityIdentifier("checkAntigravityConnection")
        }
      }
      Toggle(
        "Track Gemini model quotas",
        isOn: Binding(
          get: { config.antigravityEnabled }, set: { config.setAntigravityEnabled($0) })
      )
      .toggleStyle(.switch)
      .accessibilityIdentifier("antigravityUsageToggle")
      Text("Uses your local Antigravity sign-in.")
        .font(.system(size: 12)).foregroundStyle(.secondary)
      if case .needsAttention(let message) = connection {
        Text(message).font(.system(size: 12)).foregroundStyle(PulseDesignTokens.warning)
      }
    }
  }

  private func connectionCheckButton(_ controller: UsageController) -> some View {
    Button {
      controller.requestRefresh()
    } label: {
      HStack(spacing: 6) {
        PulseBusyGlyph(isBusy: controller.isRefreshing, startedAt: controller.refreshStartedAt) {
          Image(systemName: "arrow.clockwise")
        }
        .frame(width: 14, height: 14)
        .accessibilityHidden(true)
        Text("Check connection")
      }
    }
    .buttonStyle(PulseActionButtonStyle())
    .disabled(controller.isRefreshing)
  }

  @ViewBuilder private var tasksContent: some View {
    if let todayBridge {
      ScrollView {
        TodayTasksSettings(
          bridge: todayBridge, diaryLog: diaryLog, localSettings: localTagSettings)
      }
    } else if let diaryLog {
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          TaskDiaryLogSettingsCard(controller: diaryLog, vaultConnected: false)
          localTagSettings
        }
      }
    } else {
      localTagSettings
    }
  }

  private var localTagSettings: LocalTagSettingsView {
    LocalTagSettingsView(
      controller: localTasks, presentation: localPresentation,
      isTodayPaired: todayBridge?.isEnabled == true,
      embedsOwnScrollView: todayBridge == nil && diaryLog == nil,
      onEditingChanged: { editing.set(source: "tagEditor", editing: $0) },
      onReturnToDraft: onReturnToDraft)
  }

  private var updatesContent: some View {
    VStack(alignment: .leading, spacing: 16) {
      settingsCard {
        HStack {
          VStack(alignment: .leading, spacing: 6) {
            Text("Pulse \(updates.currentVersionText)").font(.system(size: 16, weight: .semibold))
            Text(updates.statusText).font(.system(size: 12))
              .foregroundStyle(statusColor).fixedSize(horizontal: false, vertical: true)
              .pulseContentFeedback(updates.statusText)
              .accessibilityIdentifier("updateStatusText")
          }
          Spacer(minLength: 8)
          PulseBusyGlyph(isBusy: updates.isBusy) { Color.clear }
            .frame(width: 16, height: 16)
            .accessibilityHidden(true)
        }
        HStack(spacing: 8) {
          if updates.canRestartToUpdate {
            Button("Restart and update", action: onRestartRequested)
              .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
              .accessibilityIdentifier("restartToUpdateButton")
          }
          Button("Check for updates") {
            Task { await updates.checkForUpdates() }
          }
          .buttonStyle(
            PulseActionButtonStyle(emphasis: updates.canRestartToUpdate ? .secondary : .primary)
          )
          .disabled(updates.isBusy || !updates.isUpdateSupported)
          .accessibilityIdentifier("checkForUpdatesButton")
        }
        if let release = updates.offeredRelease, let url = release.pageURL {
          HStack(spacing: 16) {
            Button("Release notes") { NSWorkspace.shared.open(url) }
              .accessibilityIdentifier("updateReleaseNotesButton")
            if !updates.canRestartToUpdate {
              Button("Skip this version") { updates.skipOfferedRelease() }.disabled(updates.isBusy)
                .accessibilityIdentifier("skipUpdateVersionButton")
            }
          }.buttonStyle(.borderless).font(.system(size: 12))
        }
      }
      settingsCard {
        preferenceRow(
          "Check for updates automatically",
          detail: "Verified updates install when you’re not working in Pulse.",
          binding: Binding(
            get: { updates.automaticChecksEnabled }, set: { updates.automaticChecksEnabled = $0 })
        )
        .disabled(!updates.isUpdateSupported).accessibilityIdentifier("automaticUpdatesToggle")
      }
    }
  }

  private var aboutContent: some View {
    VStack(alignment: .leading, spacing: 16) {
      settingsCard {
        Text("Your day, in focus.").font(.system(size: 22, weight: .semibold))
        Text("AI usage at a glance. Thoughts turned into tasks. All close at hand.")
          .font(.system(size: 14)).foregroundStyle(.secondary)
        Text(versionText).font(.system(size: 12)).foregroundStyle(.secondary)
      }
      settingsCard {
        Label("Local by design", systemImage: "lock.shield").font(
          .system(size: 14, weight: .semibold))
        Text(
          "Local tasks stay on this Mac. Synced tasks are saved in your Obsidian vault."
        )
        .font(.system(size: 13)).foregroundStyle(.secondary)
        Text("API keys stay in macOS Keychain. Pulse has no analytics.")
          .font(.system(size: 13)).foregroundStyle(.secondary)
        if let url = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
          Button("Open third-party notices") { NSWorkspace.shared.open(url) }
            .buttonStyle(.borderless).font(.system(size: 12))
        }
      }
    }
  }

  private var menuBarProviderRow: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 16) {
        VStack(alignment: .leading, spacing: 4) {
          Text("Menu bar usage").font(.system(size: 14, weight: .medium))
          Text("Choose which subscription and icon stay visible in the menu bar.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        Spacer(minLength: 0)
        Picker(
          "Menu bar usage",
          selection: Binding(
            get: { config.menuBarProvider }, set: { config.setMenuBarProvider($0) })
        ) {
          ForEach(MenuBarProvider.allCases) { provider in
            Text(provider.displayName).tag(provider)
          }
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .frame(width: 170)
        .accessibilityIdentifier("menuBarProviderPicker")
      }
      if config.menuBarProvider == .antigravity && !config.antigravityEnabled {
        HStack(spacing: 10) {
          Text("Gemini quota tracking is turned off.")
            .font(.system(size: 12)).foregroundStyle(.secondary)
          Spacer(minLength: 0)
          Button("Turn on tracking") {
            config.setAntigravityEnabled(true)
          }
          .buttonStyle(PulseActionButtonStyle())
          .accessibilityIdentifier("enableAntigravityFromMenuBarSetting")
        }
      }
    }
  }

  private func preferenceRow(_ title: String, detail: String, binding: Binding<Bool>) -> some View {
    HStack(spacing: 16) {
      VStack(alignment: .leading, spacing: 4) {
        Text(LocalizedStringKey(title)).font(.system(size: 14, weight: .medium))
        Text(LocalizedStringKey(detail)).font(.system(size: 12)).foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      Spacer(minLength: 0)
      Toggle(LocalizedStringKey(title), isOn: binding).labelsHidden().toggleStyle(.switch)
    }
  }
  private var statusColor: Color {
    if case .failed = updates.phase { return PulseDesignTokens.destructive }
    return .secondary
  }
  private var versionText: String {
    guard
      let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
        as? String
    else {
      return PulseLocalization.string("Development build")
    }
    return PulseLocalization.format("Version %@", version)
  }
  private var loginItemMessage: String {
    switch config.loginItemStatus {
    case .enabled: PulseLocalization.string("Enabled in macOS Login Items.")
    case .requiresApproval:
      PulseLocalization.string("Approve Pulse in System Settings > General > Login Items.")
    case .notRegistered: PulseLocalization.string("Not enabled in macOS Login Items.")
    case .notFound:
      PulseLocalization.string("macOS cannot locate this app for login. Try an installed build.")
    }
  }
}

@MainActor
private func settingsCard<Content: View>(@ViewBuilder content: () -> Content) -> some View {
  VStack(alignment: .leading, spacing: 12, content: content)
    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
    .pulsePaper()
}

@MainActor
private struct TodayTasksSettings: View {
  @ObservedObject var bridge: TodayTaskBridge
  var diaryLog: TaskDiaryLogController?
  let localSettings: LocalTagSettingsView
  @State private var busy = false
  @State private var errorMessage: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      settingsCard { connectionSettings }
      if let diaryLog {
        TaskDiaryLogSettingsCard(controller: diaryLog, vaultConnected: bridge.isEnabled)
      }
      localSettings
    }
  }

  private var connectionSettings: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(alignment: .top, spacing: 12) {
        VStack(alignment: .leading, spacing: 4) {
          Label("Obsidian Today Tasks", systemImage: "calendar")
            .font(.system(size: PulseDesignTokens.label, weight: .semibold))
            .foregroundStyle(.primary)
          if let vault = bridge.vaultURL {
            Text(vault.lastPathComponent)
              .lineLimit(1).truncationMode(.middle).help(vault.path)
              .accessibilityIdentifier("todayTasksVaultName")
            Text(bridge.connection.todayTaskMessage)
              .pulseContentFeedback(bridge.connection)
              .accessibilityIdentifier("todayTasksSettingsConnectionStatus")
            if bridge.pendingCount > 0 { Text(bridge.pendingStatus) }
          } else {
            Text("Sync Today Tasks from the Personal Dashboard on this Mac.")
              .fixedSize(horizontal: false, vertical: true)
          }
        }
        .font(.system(size: PulseDesignTokens.caption)).foregroundStyle(.secondary)
        Spacer(minLength: 8)
        VStack(alignment: .trailing, spacing: 4) {
          Button(
            LocalizedStringKey(bridge.vaultURL == nil ? "Choose vault…" : "Change vault…"),
            action: chooseVault
          )
          .buttonStyle(PulseActionButtonStyle()).accessibilityIdentifier("chooseTodayTasksVault")
          if bridge.vaultURL != nil {
            Button("Disconnect") { disconnect() }
              .font(.system(size: PulseDesignTokens.caption))
              .buttonStyle(.borderless)
              .accessibilityIdentifier("disconnectTodayTasksVault")
          }
        }
        .disabled(busy || bridge.hasPendingWrite)
      }
      if let errorMessage {
        PulseErrorBanner(message: errorMessage, accessibilityIdentifier: "todayTasksSettingsError")
        {
          Button("Dismiss") { self.errorMessage = nil }
        }
      }
    }
  }

  private func chooseVault() {
    guard !busy else { return }
    let panel = NSOpenPanel()
    panel.title = PulseLocalization.string("Choose an Obsidian vault")
    panel.prompt = PulseLocalization.string("Select vault")
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    if let vault = bridge.vaultURL { panel.directoryURL = vault.deletingLastPathComponent() }
    busy = true
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { finishSelection($0, panel: panel) }
    } else {
      panel.begin { finishSelection($0, panel: panel) }
    }
  }

  private func finishSelection(_ response: NSApplication.ModalResponse, panel: NSOpenPanel) {
    guard response == .OK, let url = panel.url else {
      busy = false
      return
    }
    changeVault { try await bridge.connect(to: url) }
  }

  private func disconnect() {
    guard !busy else { return }
    busy = true
    changeVault { try await bridge.disconnect() }
  }

  private func changeVault(_ action: @escaping @MainActor () async throws -> Void) {
    errorMessage = nil
    Task {
      defer { busy = false }
      do {
        try await action()
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }
}

@MainActor
private struct TaskDiaryLogSettingsCard: View {
  @ObservedObject var controller: TaskDiaryLogController
  let vaultConnected: Bool
  @State private var templateDraft = ""

  var body: some View {
    settingsCard {
      VStack(alignment: .leading, spacing: 10) {
        HStack(alignment: .center, spacing: 12) {
          VStack(alignment: .leading, spacing: 3) {
            Label("Daily Note Completion Sync", systemImage: "checkmark.circle")
              .font(.system(size: PulseDesignTokens.label, weight: .semibold))
              .foregroundStyle(.primary)
            Text(
              "Completed tasks from all lists are written to that day’s diary as - ✅ ~~task~~ `HH:mm`. Unchecking removes the entry automatically; deleting or archiving keeps the history."
            )
            .font(.system(size: PulseDesignTokens.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          }
          Spacer(minLength: 8)
          Toggle(
            "Sync completed tasks to daily note",
            isOn: Binding(get: { controller.isEnabled }, set: { controller.setEnabled($0) })
          )
          .labelsHidden()
          .toggleStyle(.switch)
          .accessibilityIdentifier("taskDiaryLogToggle")
        }
        Divider()
        VStack(alignment: .leading, spacing: 8) {
          if vaultConnected {
            let preview = controller.previewRelativePath()
            Text(PulseLocalization.format("Today’s target: %@", preview))
              .font(.system(size: PulseDesignTokens.caption))
              .foregroundStyle(.secondary)
              .lineLimit(1)
              .truncationMode(.middle)
              .help(controller.previewFileURL()?.path ?? preview)
              .accessibilityIdentifier("taskDiaryLogPreviewPath")
          } else {
            Text("No knowledge base folder selected")
              .font(.system(size: PulseDesignTokens.caption))
              .foregroundStyle(.secondary)
              .accessibilityIdentifier("taskDiaryLogPreviewPath")
          }
          HStack(spacing: 8) {
            TextField(TaskDiaryLogController.defaultPathTemplate, text: $templateDraft)
              .textFieldStyle(.roundedBorder)
              .font(.system(size: PulseDesignTokens.caption))
              .onSubmit { _ = controller.setPathTemplate(templateDraft) }
              .accessibilityIdentifier("taskDiaryLogTemplateField")
            Button("Save") { _ = controller.setPathTemplate(templateDraft) }
              .buttonStyle(PulseActionButtonStyle())
              .disabled(templateDraft == controller.pathTemplate)
              .accessibilityIdentifier("saveTaskDiaryLogTemplate")
          }
          HStack(spacing: 8) {
            if controller.pathTemplate != TaskDiaryLogController.defaultPathTemplate {
              Button("Reset default") {
                controller.resetPathTemplate()
                templateDraft = controller.pathTemplate
              }
              .buttonStyle(PulseActionButtonStyle())
              .accessibilityIdentifier("resetTaskDiaryLogTemplate")
            }
            if let fileURL = controller.previewFileURL() {
              Button("Show in Finder") {
                if FileManager.default.fileExists(atPath: fileURL.path) {
                  NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                } else {
                  let dir = fileURL.deletingLastPathComponent()
                  try? FileManager.default.createDirectory(
                    at: dir, withIntermediateDirectories: true)
                  NSWorkspace.shared.open(dir)
                }
              }
              .buttonStyle(PulseActionButtonStyle())
              .accessibilityIdentifier("revealTaskDiaryLogFile")
            }
          }
        }
        if let error = controller.lastError {
          PulseErrorBanner(message: error, accessibilityIdentifier: "taskDiaryLogError") {
            Button("Dismiss") { controller.dismissError() }
          }
        }
      }
    }
    .onAppear { templateDraft = controller.pathTemplate }
    .onChange(of: controller.pathTemplate) { templateDraft = $0 }
  }
}
