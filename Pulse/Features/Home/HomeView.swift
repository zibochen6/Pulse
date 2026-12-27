import AppKit
import SwiftUI

struct HomeView: View {
  static let popoverSize = NSSize(width: 400, height: 520)

  struct PopoverLayout: Equatable {
    let page: PopoverPage
    let vault: URL?
    let filter: LocalTaskFilter
    let stagedVersion: UpdateVersion?
    let size: NSSize
  }

  private struct TaskSurfaceMeasurement: Equatable {
    let scope: String
    let height: CGFloat
  }

  @ObservedObject var config: AppConfig
  @Environment(\.pulseHasNativeBackdrop) private var hasNativeBackdrop
  let usage: UsageController
  let vipUsage: UsageController
  let deepSeekUsage: UsageController
  let deepSeekConfiguration: DeepSeekConfiguration
  let vipConfiguration: VIPConfiguration
  let localTasks: LocalTaskController
  @ObservedObject var updates: UpdateController
  @ObservedObject var pages: PopoverPageController
  let onDeepSeekCredentialsChanged: () -> Void
  let onVIPCredentialsChanged: () -> Void
  let onQuit: () -> Void
  var onTaskEditingChanged: (Bool) -> Void = { _ in }
  @ObservedObject var localPresentation: LocalTaskPresentation = LocalTaskPresentation()
  var onOpenSettings: (SettingsDestination?, ProviderID?) -> Void = { _, _ in }
  var onOpenToolbox: () -> Void = {}
  var onOpenRecording: (() -> Void)? = nil
  var onRestartRequested: () -> Void = {}
  var resources: ResourceController?
  var onOpenResources: () -> Void = {}
  var networkStatus: NetworkStatusController?
  var clips: ClipController?
  var focusTimer = FocusTimerController()
  var antigravityUsage = UsageController(provider: InactiveSettingsProvider())
  var todayBridge: TodayTaskBridge?
  var todayPresentation = TodayTaskPresentation()
  var quickCopy: QuickCopyController?
  var onQuickCopyEditingChanged: (Bool) -> Void = { _ in }
  var onPopoverLayoutChanged: ((PopoverLayout) -> Void)?
  @State private var hidesUpdateBanner = false
  @State private var homeHeaderHeight: CGFloat = 0
  @State private var taskMeasurement: TaskSurfaceMeasurement?

  static func sizeForToday(header: CGFloat, tasks: CGFloat?) -> NSSize {
    guard header > 0, let tasks else { return popoverSize }
    return NSSize(width: popoverSize.width, height: min(popoverSize.height, ceil(header + tasks)))
  }

  private var currentTaskScope: String {
    "\(todayBridge?.vaultURL?.path ?? "local")|\(localPresentation.selectedFilter)"
  }

  private var popoverLayout: PopoverLayout {
    let vault = todayBridge?.vaultURL
    let scope = currentTaskScope
    let stagedVersion = updates.stagedRelease?.version
    let size: NSSize
    if onPopoverLayoutChanged != nil,
      pages.page == .home, localPresentation.editDraft == nil,
      hidesUpdateBanner || stagedVersion == nil,
      let measurement = taskMeasurement, measurement.scope == scope
    {
      size = Self.sizeForToday(header: homeHeaderHeight, tasks: measurement.height)
    } else {
      size = Self.popoverSize
    }
    return PopoverLayout(
      page: pages.page, vault: vault, filter: localPresentation.selectedFilter,
      stagedVersion: stagedVersion, size: size)
  }

  var body: some View {
    let layout = popoverLayout
    let measureHeader = pages.page == .home && onPopoverLayoutChanged != nil
    let paperOpacity = PulseDesignTokens.paperOpacity(
      transparencyPercent: hasNativeBackdrop ? config.effectiveWindowTransparencyPercent : 0)
    VStack(spacing: 0) {
      VStack(spacing: 0) {
        toolbar
        if pages.page == .home, let resources {
          ResourceSummaryView(controller: resources, open: onOpenResources)
        }
        if pages.page == .home, let clips { ClipResultLink(clips: clips) { pages.showClipTask() } }
        if pages.page != .quickCopy {
          HomeProviderStrip(
            config: config, usage: usage, vipUsage: vipUsage, deepSeekUsage: deepSeekUsage,
            antigravityUsage: antigravityUsage, deepSeekConfiguration: deepSeekConfiguration,
            vipConfiguration: vipConfiguration, onOpenUsage: { pages.showUsage($0) },
            onOpenSettings: { onOpenSettings(.providers, $0) }
          )
        }
      }
      .onGeometryChange(for: CGFloat?.self) { geometry in
        measureHeader ? ceil(geometry.size.height) : nil
      } action: { height in
        if let height { homeHeaderHeight = height }
      }
      PopoverContentTransition(page: pages.page) {
        Group {
          switch pages.page {
          case .clipTask:
            if let clips { ClipDetailView(clips: clips) { onOpenSettings(.clips, nil) } }
          case .home: homeContent
          case .usage(let provider): usageContent(provider)
          case .tagManagement: tagManagement
          case .quickCopy:
            if let quickCopy {
              QuickCopyView(controller: quickCopy, onEditingChanged: onQuickCopyEditingChanged)
            }
          }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .foregroundStyle(PulseDesignTokens.ink)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(
      width: layout.size.width,
      height: onPopoverLayoutChanged == nil ? layout.size.height : nil
    )
    .onAppear { onPopoverLayoutChanged?(layout) }
    .onChange(of: layout) { onPopoverLayoutChanged?($0) }
    .background(PulseDesignTokens.background.opacity(paperOpacity))
    .environment(\.pulsePaperOpacity, paperOpacity)
    .foregroundStyle(PulseDesignTokens.ink)
    .tint(PulseDesignTokens.accent)
    .clipped()
  }

  private var toolbar: some View {
    HStack(alignment: .center, spacing: 6) {
      if pages.page == .home, let networkStatus {
        NetworkStatusView(controller: networkStatus)
          .frame(maxWidth: 165, alignment: .leading)
      }
      if pages.page != .home {
        Button {
          pages.showHome()
        } label: {
          Image(systemName: "chevron.left").font(.system(size: 13, weight: .semibold))
            .frame(width: 28, height: 28)
        }
        .buttonStyle(PulseIconButtonStyle(circular: true)).help("Back to Home")
        .accessibilityLabel("Back to Home").accessibilityIdentifier("backToHomeButton")
        Text(pageTitle)
          .font(.system(size: PulseDesignTokens.toolbarTitle, weight: .bold))
          .accessibilityAddTraits(.isHeader)
      }
      Spacer(minLength: 0)
      if pages.page == .home {
        if let onOpenRecording {
          Button(action: onOpenRecording) {
            Image(systemName: "record.circle")
              .font(.system(size: 15, weight: .semibold))
              .foregroundStyle(PulseDesignTokens.destructive)
          }
          .buttonStyle(PulseIconButtonStyle(circular: true))
          .help(PulseLocalization.string("Screen Recording"))
          .accessibilityLabel(PulseLocalization.string("Screen Recording"))
          .accessibilityIdentifier("openRecordingButton")
          .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
            ["openRecordingButton": $0]
          }
        }
        if let clips {
          ClipHomeButton(
            clips: clips, open: { pages.showClipTask() },
            configure: { onOpenSettings(.clips, nil) })
        }
        HomeFocusButton(timer: focusTimer)
        if quickCopy != nil { quickCopyShortcut }
        toolboxShortcut
      }
      Button {
        onOpenSettings(nil, nil)
      } label: {
        Image(systemName: "gearshape").font(.system(size: 14, weight: .medium))
          .frame(width: 28, height: 28)
      }
      .buttonStyle(PulseIconButtonStyle(circular: true)).help("Settings")
      .accessibilityLabel("Open Settings").accessibilityIdentifier("openSettingsButton")
      .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
        ["openSettingsButton": $0]
      }
    }
    .frame(minHeight: pages.page == .home ? 36 : 48)
    .padding(.horizontal, PulseDesignTokens.contentInset)
    .padding(.vertical, 4)
  }

  private var quickCopyShortcut: some View {
    Button {
      pages.showQuickCopy()
    } label: {
      Image(systemName: "doc.on.doc")
        .font(.system(size: 13.5, weight: .medium))
        .frame(width: 28, height: 28)
    }
    .buttonStyle(PulseIconButtonStyle(circular: true))
    .help("Quick Copy")
    .accessibilityLabel("Quick Copy")
    .accessibilityIdentifier("openQuickCopyButton")
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["openQuickCopyButton": $0]
    }
  }

  private var toolboxShortcut: some View {
    Button(action: onOpenToolbox) {
      Image(systemName: "wrench.and.screwdriver")
        .font(.system(size: 13, weight: .medium))
        .frame(width: 28, height: 28)
    }
    .buttonStyle(PulseIconButtonStyle(circular: true))
    .help("Toolbox")
    .accessibilityLabel("Open Toolbox")
    .accessibilityIdentifier("openToolboxButton")
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["openToolboxButton": $0]
    }
  }

  private var pageTitle: String {
    switch pages.page {
    case .clipTask: PulseLocalization.string("Recording edits")
    case .home: "Pulse"
    case .usage(let provider): provider.name
    case .tagManagement: PulseLocalization.string("All tags")
    case .quickCopy: PulseLocalization.string("Quick Copy")
    }
  }

  private var homeContent: some View {
    VStack(spacing: 0) {
      if !hidesUpdateBanner, let release = updates.stagedRelease {
        PulseUpdateBanner(
          version: release.version.description, onRestart: onRestartRequested,
          onDismiss: { hidesUpdateBanner = true })
      }
      Group {
        if let todayBridge {
          HomeTaskLists(
            bridge: todayBridge, presentation: todayPresentation,
            localTasks: localTasks, localPresentation: localPresentation,
            onEditingChanged: onTaskEditingChanged, onManageTags: { pages.showTagManagement() },
            onHeight: { height in
              let scope = currentTaskScope
              let measurement = height.map { TaskSurfaceMeasurement(scope: scope, height: $0) }
              if measurement != taskMeasurement { taskMeasurement = measurement }
            })
        } else {
          LocalTasksView(
            controller: localTasks, presentation: localPresentation,
            onEditingChanged: onTaskEditingChanged, onManageTags: { pages.showTagManagement() },
            onHeight: { height in
              let scope = currentTaskScope
              let measurement = height.map { TaskSurfaceMeasurement(scope: scope, height: $0) }
              if measurement != taskMeasurement { taskMeasurement = measurement }
            })
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("tasksRegion")
    }
  }

  private func usageContent(_ provider: ProviderID) -> some View {
    ScrollView {
      UsageView(
        usage: usage, vipUsage: vipUsage, deepSeekUsage: deepSeekUsage,
        antigravityUsage: antigravityUsage,
        onAddProvider: { onOpenSettings(.providers, provider) }, provider: provider
      )
      .padding(16)
    }.accessibilityIdentifier("usageDetailRegion")
  }

  private var tagManagement: some View {
    Group {
      LocalTagSettingsView(
        controller: localTasks, presentation: localPresentation,
        isTodayPaired: todayBridge?.isEnabled == true,
        onEditingChanged: onTaskEditingChanged,
        onReturnToDraft: { pages.showHome() },
        onSelectTag: { id in
          localPresentation.selectedFilter = id.map(LocalTaskFilter.tag) ?? .untagged
          pages.showHome()
        }
      )
      .padding(16)
    }
  }
}

private struct HomeFocusButton: View {
  @ObservedObject var timer: FocusTimerController

  var body: some View {
    let startTitle = PulseLocalization.string("Focus 30 min")
    if timer.isRunning {
      TimelineView(.periodic(from: .now, by: 1)) { _ in
        let seconds = timer.remainingSeconds
        let countdown = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        button(
          helpText: PulseLocalization.format("Focus %@ · Click to cancel", countdown),
          accessibilityText: PulseLocalization.format("%@ · Cancel", countdown))
      }
    } else {
      let label = timer.justCompleted ? PulseLocalization.string("Focus complete") : startTitle
      button(helpText: label, accessibilityText: label)
    }
  }

  private func button(helpText: String, accessibilityText: String) -> some View {
    let indicator: (symbol: String, color: Color) =
      if timer.isRunning {
        ("stop.circle.fill", PulseDesignTokens.accent)
      } else if timer.justCompleted {
        ("checkmark", PulseDesignTokens.success)
      } else {
        ("timer", PulseDesignTokens.ink)
      }
    return Button {
      if timer.isRunning {
        timer.cancel()
      } else {
        timer.start()
      }
    } label: {
      Image(systemName: indicator.symbol)
        .font(.system(size: 13.5, weight: .medium))
        .foregroundStyle(indicator.color)
        .pulseContentFeedback(indicator.symbol)
        .frame(width: 28, height: 28)
    }
    .buttonStyle(PulseIconButtonStyle(circular: true, isActive: timer.isRunning))
    .help(helpText)
    .accessibilityLabel(accessibilityText)
    .accessibilityIdentifier("focusTimerButton")
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["focusTimerButton": $0]
    }
  }
}

private struct HomeProviderStrip: View {
  @ObservedObject var config: AppConfig
  @ObservedObject var usage: UsageController
  @ObservedObject var vipUsage: UsageController
  @ObservedObject var deepSeekUsage: UsageController
  @ObservedObject var antigravityUsage: UsageController
  @ObservedObject var deepSeekConfiguration: DeepSeekConfiguration
  @ObservedObject var vipConfiguration: VIPConfiguration
  let onOpenUsage: (ProviderID) -> Void
  let onOpenSettings: (ProviderID) -> Void

  var body: some View {
    VStack(spacing: 0) {
      ViewThatFits(in: .horizontal) {
        providerRow
        ScrollView(.horizontal) { providerRow }
      }
      .frame(height: 32)
      .padding(.bottom, 8)
      Rectangle().fill(PulseDesignTokens.border).frame(height: 1)
        .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
          ["providerDivider": $0]
        }
    }
    .padding(.horizontal, PulseDesignTokens.contentInset)
  }

  private var providerRow: some View {
    ProviderStatusLayout {
      AIStatusSummary(state: usage.state) {
        usage.requestRefresh()
        onOpenUsage(.codex)
      }
      if config.vipBalanceEnabled {
        VIPStatusSummary(state: vipUsage.state, isConfigured: vipConfiguration.hasAPIKey) {
          if vipConfiguration.hasAPIKey {
            vipUsage.requestRefresh()
            onOpenUsage(.vip)
          } else {
            onOpenSettings(.vip)
          }
        }
      }
      if config.deepSeekBalanceEnabled {
        DeepSeekStatusSummary(
          state: deepSeekUsage.state, isConfigured: deepSeekConfiguration.hasAPIKey
        ) {
          if deepSeekConfiguration.hasAPIKey {
            deepSeekUsage.requestRefresh()
            onOpenUsage(.deepSeek)
          } else {
            onOpenSettings(.deepSeek)
          }
        }
      }
      if config.antigravityEnabled {
        AntigravityStatusSummary(state: antigravityUsage.state) {
          onOpenUsage(.antigravity)
        }
      }
    }
  }
}
