import SwiftUI

struct TodayTaskDraft {
  let id = UUID()
  var title = ""
  var focusRequest: UUID? = UUID()
}

/// The bridge owns all row values and the grouping for the next visit.
/// Only the order of the IDs seen on this visit survives a refresh.
struct TodayTaskOrder: Equatable {
  struct Scope: Equatable {
    let vault: URL
    let day: String?
    let visit: UUID?
  }

  private var scope: Scope?
  private var ids: [String] = []

  mutating func update(_ tasks: [TodayBridgeTask], in scope: Scope) -> [TodayBridgeTask] {
    guard scope == self.scope, !ids.isEmpty else {
      self.scope = scope
      ids = tasks.map(\.id)
      return tasks
    }
    if ids.elementsEqual(tasks.lazy.map(\.id)) { return tasks }

    var remaining = Dictionary(
      tasks.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var rows = ids.compactMap { remaining.removeValue(forKey: $0) }
    if remaining.isEmpty, rows.count == ids.count { return rows }

    // A queued add and its eventual board row have different IDs. Titles
    // cannot identify the replacement, even if a receipt arrived with it.
    for task in tasks where remaining.removeValue(forKey: task.id) != nil {
      rows.append(task)
    }
    ids = rows.map(\.id)
    return rows
  }
}

/// Unsaved input belongs to the originating vault across panel closures and
/// changes in the paired vault.
@MainActor
final class TodayTaskPresentation: ObservableObject {
  @Published private(set) var drafts: [URL: TodayTaskDraft] = [:]
  @Published private(set) var actionErrors: [URL: String] = [:]
  @Published private(set) var submittingDrafts = Set<UUID>()
  @Published private(set) var submittingTaskIDs = Set<String>()
  @Published private(set) var popoverVisit: UUID?
  @Published private(set) var focusedVault: URL?
  @Published private(set) var pendingFocusVault: URL?
  let composerActivation = TaskEntryActivation()

  var hasUnsavedEdits: Bool {
    drafts.values.contains { !$0.title.isEmpty }
  }

  var hasPendingSubmission: Bool { !submittingDrafts.isEmpty || !submittingTaskIDs.isEmpty }

  func beginPopoverVisit() { popoverVisit = UUID() }
  func endPopoverVisit() { popoverVisit = nil }

  func isEditing(in vault: URL) -> Bool {
    guard let draft = drafts[vault], draft.focusRequest != nil else { return false }
    return pendingFocusVault == vault || focusedVault == vault || !draft.title.isEmpty
      || submittingDrafts.contains(draft.id)
  }

  func setFocus(_ focused: Bool, in vault: URL, request: UUID? = nil) {
    if let request, drafts[vault]?.focusRequest != request { return }
    if focused {
      if focusedVault != vault { focusedVault = vault }
      if pendingFocusVault == vault { pendingFocusVault = nil }
    } else if focusedVault == vault {
      focusedVault = nil
    }
  }

  func clearComposerFocus(in vault: URL) {
    if pendingFocusVault == vault { pendingFocusVault = nil }
    setFocus(false, in: vault)
  }

  func beginDraft(in vault: URL) {
    if var draft = drafts[vault] {
      draft.focusRequest = UUID()
      drafts[vault] = draft
    } else {
      drafts[vault] = TodayTaskDraft()
    }
    pendingFocusVault = vault
    composerActivation.configureField()
  }

  func collapseDraft(in vault: URL) {
    drafts[vault]?.focusRequest = nil
    clearComposerFocus(in: vault)
    composerActivation.configureField()
  }

  func setTitle(_ title: String, in vault: URL, request: UUID) {
    guard let draft = drafts[vault], draft.focusRequest == request,
      draft.title != title, !submittingDrafts.contains(draft.id)
    else { return }
    drafts[vault]?.title = title
  }

  func discardDraft(in vault: URL) {
    guard let draft = drafts[vault], !submittingDrafts.contains(draft.id) else { return }
    drafts.removeValue(forKey: vault)
    clearComposerFocus(in: vault)
  }

  func discardAllDrafts() {
    guard !hasPendingSubmission else { return }
    drafts.removeAll()
    focusedVault = nil
    pendingFocusVault = nil
  }

  func clearError(in vault: URL) {
    if actionErrors[vault] != nil { actionErrors.removeValue(forKey: vault) }
  }

  func perform(
    in vault: URL, bridge: TodayTaskBridge, taskID: String? = nil,
    action: @escaping @MainActor () async throws -> Void
  ) {
    guard bridge.vaultURL == vault else { return }
    // Close the gap between the click and the durable queue publishing isPending.
    if let taskID {
      guard !submittingTaskIDs.contains(taskID),
        bridge.tasks.first(where: { $0.id == taskID })?.isPending == false
      else { return }
      submittingTaskIDs.insert(taskID)
    }
    let day = bridge.currentDay
    clearError(in: vault)
    Task {
      defer { if let taskID { submittingTaskIDs.remove(taskID) } }
      guard bridge.vaultURL == vault, taskID == nil || bridge.currentDay == day else { return }
      do { try await action() } catch { actionErrors[vault] = error.localizedDescription }
    }
  }

  func submitDraft(in vault: URL, bridge: TodayTaskBridge) {
    guard let draft = drafts[vault], draft.focusRequest != nil,
      !draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      submittingDrafts.insert(draft.id).inserted
    else { return }
    clearError(in: vault)
    Task {
      defer { submittingDrafts.remove(draft.id) }
      guard bridge.vaultURL == vault else { return }
      do {
        try await bridge.add(draft.title)
        if drafts[vault]?.id == draft.id {
          drafts.removeValue(forKey: vault)
          clearComposerFocus(in: vault)
        }
      } catch {
        actionErrors[vault] = error.localizedDescription
      }
    }
  }
}

@MainActor
struct HomeTaskLists: View {
  @ObservedObject var bridge: TodayTaskBridge
  @ObservedObject var presentation: TodayTaskPresentation
  @ObservedObject var localTasks: LocalTaskController
  @ObservedObject var localPresentation: LocalTaskPresentation
  let onEditingChanged: (Bool) -> Void
  let onManageTags: () -> Void
  var onTodayHeight: (URL?, CGFloat?) -> Void = { _, _ in }
  var onHeight: ((CGFloat?) -> Void)? = nil
  @State private var tagBarHeight: CGFloat = 40
  @State private var tagEntryHeight: CGFloat = 0
  @State private var undoBarHeight: CGFloat = 0

  private var showingToday: Bool {
    bridge.vaultURL != nil
      && localPresentation.selectedFilter == .untagged
      && localPresentation.editDraft == nil
  }

  private var externalChromeHeight: CGFloat {
    let entry = localPresentation.tagIntent == nil ? 0 : tagEntryHeight
    let undo = localTasks.deletionHistory.isEmpty ? 0 : undoBarHeight
    return tagBarHeight + entry + undo
  }

  private func reportEditing() {
    let todayActive = bridge.vaultURL.map { presentation.isEditing(in: $0) } ?? false
    onEditingChanged(todayActive || localPresentation.isInteractionActive)
  }

  private func reportHeight(_ height: CGFloat?, for vault: URL) {
    onTodayHeight(vault, height)
    onHeight?(height)
  }

  var body: some View {
    if let vault = bridge.vaultURL {
      VStack(spacing: 0) {
        if localPresentation.editDraft == nil {
          TaskTagBar(
            controller: localTasks,
            presentation: localPresentation,
            defaultTabTitle: PulseLocalization.string("Today Tasks"),
            defaultTabHelp: PulseLocalization.string("Obsidian Today Tasks · Daily plan and habits"),
            onEditingChanged: { _ in reportEditing() },
            onManageTags: onManageTags
          )
          .disabled(localTasks.document == nil)
          .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
            if height > 0, height != tagBarHeight { tagBarHeight = height }
          }
          if localPresentation.tagIntent != nil {
            LocalTagEntry(controller: localTasks, presentation: localPresentation)
              .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
                if height != tagEntryHeight { tagEntryHeight = height }
              }
          }
        }
        if showingToday {
          TodayTasksView(
            vault: vault, bridge: bridge, presentation: presentation,
            showsStandaloneHeading: false,
            externalTopBarHeight: externalChromeHeight,
            onEditingChanged: { _ in reportEditing() },
            onHeight: { reportHeight($0, for: vault) }
          )
          .id(vault)
        } else {
          LocalTasksView(
            controller: localTasks, presentation: localPresentation,
            onEditingChanged: { _ in reportEditing() },
            onManageTags: onManageTags,
            showsTagBar: false,
            showsUndoBar: false,
            isTodayPaired: true,
            externalChromeHeight: externalChromeHeight,
            onHeight: { reportHeight($0, for: vault) }
          )
        }
        LocalDeletionUndoBar(controller: localTasks, presentation: localPresentation)
          .onGeometryChange(for: CGFloat.self) { ceil($0.size.height) } action: { height in
            if height != undoBarHeight { undoBarHeight = height }
          }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .onAppear {
        if let tags = localTasks.document?.tags {
          localPresentation.reconcileTags(tags)
          localPresentation.reconcileTagOrder(tags)
        }
        if localPresentation.tagIntent == nil { tagEntryHeight = 0 }
        if localTasks.deletionHistory.isEmpty { undoBarHeight = 0 }
        reportEditing()
      }
      .task {
        if localTasks.document == nil { await localTasks.refresh() }
        await localTasks.resetRepeatingTasks()
      }
      .onChange(of: localTasks.document?.tags) { tags in
        if let tags {
          localPresentation.reconcileTags(tags)
          localPresentation.reconcileTagOrder(tags)
        }
      }
      .onChange(of: localPresentation.tagIntent == nil) { hidden in
        if hidden { tagEntryHeight = 0 }
      }
      .onChange(of: localTasks.deletionHistory.isEmpty) { empty in
        if empty { undoBarHeight = 0 }
      }
      .onChange(of: localPresentation.editDraft != nil) { editing in
        if editing { reportHeight(nil, for: vault) }
      }
      .onChange(of: localPresentation.isInteractionActive) { _ in reportEditing() }
      .onDisappear {
        localPresentation.clearComposerFocus()
        localPresentation.endTagDrag()
        onEditingChanged(false)
      }
    } else {
      LocalTasksView(
        controller: localTasks, presentation: localPresentation,
        onEditingChanged: onEditingChanged, onManageTags: onManageTags,
        onHeight: {
          onTodayHeight(nil, nil)
          onHeight?($0)
        }
      )
    }
  }
}

@MainActor
private struct TodayTasksView: View {
  let vault: URL
  @ObservedObject var bridge: TodayTaskBridge
  @ObservedObject var presentation: TodayTaskPresentation
  var showsStandaloneHeading = true
  var externalTopBarHeight: CGFloat = 0
  let onEditingChanged: (Bool) -> Void
  let onHeight: (CGFloat?) -> Void
  // Switching tabs or leaving Home unmounts this view. Reopening the same
  // hosting controller instead changes the visit in the order's scope.
  @State private var order = TodayTaskOrder()
  @State private var rowHeight: CGFloat?
  @State private var footerHeight: CGFloat?
  @State private var cardHeaderHeight: CGFloat = 0
  private static let headingLabelHeight: CGFloat = 28
  private static let headingInset: CGFloat = 6
  private static let bottomInset: CGFloat = 10
  private static var headingHeight: CGFloat {
    headingLabelHeight + 2 * headingInset
  }

  private var isEditing: Bool { presentation.isEditing(in: vault) }
  private var canQueue: Bool {
    bridge.connection != .protocolMismatch && bridge.connection != .storageUnavailable
  }
  private var canMeasureCompactHeight: Bool { bridge.tasks.count + bridge.failures.count < 12 }
  private var compactHeight: CGFloat? {
    guard canMeasureCompactHeight, let rowHeight, let footerHeight else { return nil }
    let topHeight = showsStandaloneHeading ? Self.headingHeight : externalTopBarHeight
    let embeddedHeader = showsStandaloneHeading ? 0 : cardHeaderHeight
    let topPadding: CGFloat = showsStandaloneHeading ? 0 : 4
    return topHeight + topPadding + embeddedHeader + rowHeight
      + footerHeight + TaskPaper.contentInset * 2 + Self.bottomInset
  }

  private var statusTint: Color {
    switch bridge.connection {
    case .connected where hasError: PulseDesignTokens.destructive
    case .connected where bridge.pendingCount > 0: PulseDesignTokens.warning
    case .connected: PulseDesignTokens.success
    case .waiting, .off: PulseDesignTokens.warning
    case .sourceUnavailable, .protocolMismatch, .storageUnavailable: PulseDesignTokens.destructive
    }
  }

  private var hasError: Bool { !bridge.failures.isEmpty || presentation.actionErrors[vault] != nil }

  private var statusTitle: String {
    if bridge.pendingCount > 0 { return bridge.pendingStatus }
    return bridge.connection == .connected && !hasError
      ? PulseLocalization.string("Synced")
      : bridge.connection.todayTaskMessage
  }

  var body: some View {
    let measuresRows = canMeasureCompactHeight
    // Reconcile before drawing. Updating only in onChange would show a frame
    // of the bridge's new grouping before the clicked row returned to its slot.
    var nextOrder = order
    let tasks = nextOrder.update(
      bridge.tasks,
      in: .init(vault: vault, day: bridge.currentDay, visit: presentation.popoverVisit))
    VStack(spacing: 0) {
      if showsStandaloneHeading { heading }
      VStack(spacing: 0) {
        if !showsStandaloneHeading {
          TaskCardHeader(
            leadingLabel: statusTitle,
            leadingDotColor: statusTint,
            completed: bridge.tasks.count(where: \.completed),
            total: bridge.tasks.count
          )
          .help(statusTitle)
          .accessibilityIdentifier("todayTasksCompletionSummary")
          .onGeometryChange(for: CGFloat.self) { geometry in
            ceil(geometry.size.height)
          } action: { height in
            if height != cardHeaderHeight { cardHeaderHeight = height }
          }
        }
        ScrollView {
          // Keep variable-height notices out of the task height estimate. Mixing
          // the two can make the compact viewport oscillate on a failed sync.
          VStack(alignment: .leading, spacing: 2) {
            syncNotices
            LazyVStack(alignment: .leading, spacing: 2) { rows(tasks) }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          .onGeometryChange(for: CGFloat?.self) { geometry in
            measuresRows ? ceil(geometry.size.height) : nil
          } action: { height in
            rowHeight = height
          }
        }
        .accessibilityIdentifier("obsidianTodayTaskList")
        .frame(maxHeight: measuresRows ? rowHeight : nil)
        composer
          .onGeometryChange(for: CGFloat?.self) { geometry in
            measuresRows ? ceil(geometry.size.height) : nil
          } action: { height in
            footerHeight = height
          }
      }
      .padding(TaskPaper.contentInset)
      .modifier(TaskPaper())
      .padding(.horizontal, PulseDesignTokens.contentInset)
      .padding(.top, showsStandaloneHeading ? 0 : 4)
      .padding(.bottom, Self.bottomInset)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    .onAppear {
      if order != nextOrder { order = nextOrder }
      onEditingChanged(isEditing)
      onHeight(compactHeight)
    }
    .onChange(of: nextOrder) { order = $0 }
    .onChange(of: compactHeight, perform: onHeight)
    .onChange(of: isEditing) { onEditingChanged($0) }
    .onChange(of: canQueue) { if !$0 { presentation.clearComposerFocus(in: vault) } }
    .onDisappear {
      presentation.clearComposerFocus(in: vault)
      onEditingChanged(false)
    }
  }

  private var heading: some View {
    let completed = bridge.tasks.count(where: \.completed)
    return HStack(spacing: 8) {
      Text("Today Tasks")
        .font(.system(size: 18, weight: .bold))
        .foregroundStyle(PulseDesignTokens.ink)
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier("todayTasksHeading")
      Spacer(minLength: 4)
      if bridge.pendingCount > 0 {
        Text(bridge.pendingStatus)
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(statusTint)
          .lineLimit(1)
          .help(bridge.pendingStatus)
      }
      HStack(spacing: 4) {
        Text("Completed")
        let progress = "\(completed)/\(bridge.tasks.count)"
        Text(verbatim: progress).monospacedDigit()
      }
      .font(.system(size: PulseDesignTokens.caption, weight: .medium))
      .foregroundStyle(PulseDesignTokens.muted)
      .accessibilityElement(children: .combine)
    }
    .frame(height: Self.headingLabelHeight)
    .padding(.horizontal, PulseDesignTokens.contentInset)
    .padding(.vertical, Self.headingInset)
  }

  @ViewBuilder private var syncNotices: some View {
    if bridge.connection != .connected {
      Text(bridge.connection.todayTaskMessage)
        .font(.system(size: PulseDesignTokens.caption))
        .foregroundStyle(PulseDesignTokens.muted)
        .padding(.vertical, 5)
        .transition(.identity)
        .accessibilityIdentifier("todayTasksSyncStatus")
    }
    if let message = presentation.actionErrors[vault] {
      PulseErrorBanner(message: message, accessibilityIdentifier: "todayTasksActionError") {
        Button("Dismiss") { presentation.clearError(in: vault) }
      }
    }
    if !bridge.failures.isEmpty {
      LazyVStack(alignment: .leading, spacing: 2) {
        ForEach(bridge.failures) { failure in
          PulseErrorBanner(
            message: PulseLocalization.format(
              "%@ — %@", failure.title, failure.todayTaskMessage)
          ) {
            if failure.canRetry {
              Button("Retry") { perform { try await bridge.retry(failure.id) } }
            }
            Button("Dismiss") { perform { try await bridge.dismissFailure(failure.id) } }
          }
          .accessibilityIdentifier("todayTaskFailure.\(failure.id)")
        }
      }
    }
  }

  @ViewBuilder private func rows(_ tasks: [TodayBridgeTask]) -> some View {
    if tasks.isEmpty && bridge.connection == .connected {
      Text("No tasks yet")
        .font(.system(size: PulseDesignTokens.footnote))
        .foregroundStyle(PulseDesignTokens.muted).padding(.vertical, 12)
    }
    ForEach(tasks) { task in
      TodayTaskRow(
        task: task, canQueue: canQueue,
        isSubmitting: presentation.submittingTaskIDs.contains(task.id),
        onToggle: {
          perform(taskID: task.id) {
            try await bridge.setCompleted(!task.completed, taskID: task.id)
          }
        },
        onDelete: {
          perform(taskID: task.id) { try await bridge.delete(taskID: task.id) }
        })
    }
  }

  private func entryField() -> TaskEntryField {
    let request = bridge.vaultURL == vault ? presentation.drafts[vault]?.focusRequest : nil
    let presenter = presentation
    return TaskEntryField(
      text: Binding(
        get: { presenter.drafts[vault]?.title ?? "" },
        set: {
          guard let request, bridge.vaultURL == vault else { return }
          presenter.setTitle($0, in: vault, request: request)
        }),
      placeholder: "Add to Today…", identifier: "todayTaskTextField",
      focusRequest: presentation.pendingFocusVault == vault ? request : nil,
      isEnabled: canQueue && !isBusy, onSubmit: submit,
      onFocusChanged: { if let request { presenter.setFocus($0, in: vault, request: request) } },
      onCancel: { presenter.collapseDraft(in: vault) },
      isShown: request != nil, editingID: request,
      activation: presenter.composerActivation, configurationAfterActivation: entryField)
  }

  private var isBusy: Bool {
    guard let draft = presentation.drafts[vault] else { return false }
    return presentation.submittingDrafts.contains(draft.id)
  }

  private var composer: some View {
    let draft = presentation.drafts[vault]
    let isExpanded = draft?.focusRequest != nil
    let escapeAction: (() -> Void)? = isExpanded ? { collapseFromKeyboard() } : nil
    return VStack(alignment: .trailing, spacing: 4) {
      ZStack {
        HStack(spacing: 6) {
          entryField().frame(height: 26)
            .accessibilityHidden(!isExpanded)
          if isExpanded {
            TaskWriteIndicator(isBusy: isBusy)
            Button("Add", action: submit)
              .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
              .disabled(
                !canQueue || isBusy
                  || draft?.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
              )
              .help("Add task (Return)")
              .accessibilityLabel("Add task").accessibilityIdentifier("saveTodayTaskButton")
            Button {
              presentation.collapseDraft(in: vault)
            } label: {
              Image(systemName: "xmark").font(.system(size: 11))
            }
            .buttonStyle(PulseIconButtonStyle())
            .help("Collapse input (Esc)").accessibilityLabel("Collapse input")
            .accessibilityIdentifier("collapseTodayTaskButton")
          }
        }
        if !isExpanded {
          TaskPaperAddButton(
            identifier: "addTodayTaskButton",
            title: PulseLocalization.string("Add to Today…")
          ) {
            presentation.beginDraft(in: vault)
          }
          .disabled(!canQueue || isBusy)
          .transition(.identity)
        }
      }
      .padding(.top, 6)
      .frame(minHeight: 36)
      if isExpanded, draft?.title.isEmpty == false {
        Button("Discard draft") { presentation.discardDraft(in: vault) }
          .buttonStyle(.borderless).font(.system(size: PulseDesignTokens.caption))
          .disabled(isBusy)
      }
    }
    .onExitCommand(perform: escapeAction)
  }

  private func collapseFromKeyboard() {
    guard !presentation.composerActivation.isComposing else { return }
    presentation.collapseDraft(in: vault)
  }

  private func submit() {
    guard canQueue, presentation.composerActivation.finishInput() else { return }
    presentation.submitDraft(in: vault, bridge: bridge)
  }

  private func perform(
    taskID: String? = nil, _ action: @escaping @MainActor () async throws -> Void
  ) {
    presentation.perform(in: vault, bridge: bridge, taskID: taskID, action: action)
  }
}

private struct TodayTaskRow: View {
  let task: TodayBridgeTask
  let canQueue: Bool
  let isSubmitting: Bool
  let onToggle: () -> Void
  let onDelete: () -> Void
  @Environment(\.pulseReduceMotion) private var reduceMotion
  @State private var hovered = false
  @FocusState private var deleteFocused: Bool

  private var isEditable: Bool { canQueue && !isSubmitting && !task.isPending }
  private var canDelete: Bool { task.source != .habit }
  private var deleteTitle: String { task.source == .quick ? "Delete task" : "Remove from Today" }

  var body: some View {
    HStack(alignment: .top, spacing: 6) {
      Button(action: onToggle) {
        TaskCheckboxGlyph(completed: task.completed)
      }
      .buttonStyle(PulseIconButtonStyle(isPending: isSubmitting || task.isPending))
      .disabled(!isEditable)
      .help(PulseLocalization.string(task.completed ? "Mark incomplete" : "Mark complete"))
      .accessibilityLabel(
        PulseLocalization.format(
          task.completed ? "Mark incomplete: %@" : "Mark complete: %@", task.title)
      )
      .accessibilityValue(
        PulseLocalization.string(
          task.isPending ? "Waiting to sync" : (task.completed ? "Completed" : "Not completed"))
      )
      .accessibilityIdentifier("todayTaskCheckbox.\(task.id)")
      TaskCompletionTitle(text: task.title, completed: task.completed)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
      ZStack {
        if canDelete {
          Button(action: onDelete) {
            Image(systemName: task.source == .quick ? "trash" : "calendar.badge.minus")
              .font(.system(size: 12)).foregroundStyle(.secondary)
          }
          .buttonStyle(PulseIconButtonStyle(isPending: isSubmitting)).disabled(!isEditable)
          .focused($deleteFocused)
          .opacity(!task.isPending && (hovered || deleteFocused) ? 1 : 0)
          .animation(reduceMotion ? nil : PulseDesignTokens.hoverAnimation, value: hovered)
          .accessibilityHidden(task.isPending)
          .help(PulseLocalization.string(deleteTitle))
          .accessibilityLabel(
            PulseLocalization.format(
              task.source == .quick ? "Delete task: %@" : "Remove from Today: %@", task.title)
          )
          .accessibilityIdentifier("deleteTodayTaskButton.\(task.id)")
        } else if !task.isPending {
          Image(systemName: "repeat")
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(PulseDesignTokens.muted)
            .help(PulseLocalization.string("Daily habit"))
            .accessibilityLabel(PulseLocalization.string("Daily habit"))
            .accessibilityIdentifier("todayHabitBadge.\(task.id)")
        }
        if task.isPending {
          Image(systemName: "clock").font(.system(size: 12))
            .foregroundStyle(.secondary)
            .help("Waiting to sync").accessibilityLabel("Waiting to sync")
            .transition(.identity)
        }
      }
      .frame(width: 28, height: 28)
    }
    .padding(.horizontal, 2)
    .padding(.vertical, 1)
    .background {
      RoundedRectangle(cornerRadius: PulseDesignTokens.cornerSmall)
        .fill(hovered ? PulseDesignTokens.hoverFill : .clear)
        .pulsePointerFeedback(isPressed: false, isHovered: hovered)
    }
    .contentShape(Rectangle())
    .onHover { hovered = $0 }
    .contextMenu {
      if canDelete {
        Button(
          PulseLocalization.string(deleteTitle),
          role: task.source == .quick ? .destructive : nil, action: onDelete
        )
        .disabled(!isEditable)
      }
    }
  }
}

struct TaskCardHeader: View {
  let leadingLabel: String
  var leadingDotColor: Color? = nil
  let completed: Int
  let total: Int
  var archiveAction: (() -> Void)? = nil
  var archiveTitle: String = PulseLocalization.string("Archive done")
  var archiveHelp: String? = nil
  var archiveAccessibilityLabel: String? = nil
  var archiveEnabled = true
  var archiveBusy = false

  private var allDone: Bool { total > 0 && completed == total }

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 6) {
        HStack(spacing: 6) {
          if let leadingDotColor {
            Circle()
              .fill(leadingDotColor)
              .frame(width: 6, height: 6)
              .accessibilityHidden(true)
          }
          Text(leadingLabel)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(PulseDesignTokens.muted)
            .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        Spacer(minLength: 6)
        if let archiveAction {
          TaskHeaderArchiveButton(
            title: archiveTitle,
            emphasized: allDone,
            isBusy: archiveBusy,
            action: archiveAction
          )
          .disabled(!archiveEnabled || archiveBusy)
          .help(archiveHelp ?? archiveTitle)
          .accessibilityLabel(archiveAccessibilityLabel ?? archiveTitle)
          .accessibilityIdentifier("archiveCompletedLocalTasksButton")
        }
        HStack(spacing: 4) {
          Text("Completed")
          let progress = "\(completed)/\(total)"
          Text(verbatim: progress).monospacedDigit()
        }
        .font(.system(size: 11.5, weight: allDone ? .semibold : .medium))
        .foregroundStyle(allDone ? PulseDesignTokens.success : PulseDesignTokens.muted)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityElement(children: .combine)
      }
      .frame(minHeight: 20)
      .padding(.horizontal, 4)
      Rectangle()
        .fill(PulseDesignTokens.border.opacity(0.55))
        .frame(height: 0.5)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }
  }
}

private struct TaskHeaderArchiveButton: View {
  let title: String
  let emphasized: Bool
  let isBusy: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 3.5) {
        PulseBusyGlyph(isBusy: isBusy) {
          Image(systemName: "archivebox")
            .font(.system(size: 10, weight: .semibold))
        }
        .frame(width: 11, height: 11)
        .accessibilityHidden(true)
        Text(title)
          .font(.system(size: 11, weight: .medium))
          .lineLimit(1)
      }
      .fixedSize(horizontal: true, vertical: false)
    }
    .buttonStyle(TaskHeaderArchiveButtonStyle(emphasized: emphasized))
  }
}

private struct TaskHeaderArchiveButtonStyle: ButtonStyle {
  let emphasized: Bool

  func makeBody(configuration: Configuration) -> some View {
    StyleBody(configuration: configuration, emphasized: emphasized)
  }

  private struct StyleBody: View {
    let configuration: ButtonStyleConfiguration
    let emphasized: Bool
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @FocusState private var focused: Bool

    private var isPressed: Bool { isEnabled && configuration.isPressed }

    private var fill: Color {
      if emphasized {
        if isPressed { return PulseDesignTokens.primaryActionPressed }
        return isHovered && isEnabled
          ? PulseDesignTokens.primaryActionHover : PulseDesignTokens.primaryActionFill
      }
      if isPressed { return PulseDesignTokens.accent.opacity(0.16) }
      if isHovered && isEnabled { return PulseDesignTokens.accent.opacity(0.10) }
      return PulseDesignTokens.secondarySurface
    }

    var body: some View {
      configuration.label
        .padding(.horizontal, 7)
        .frame(height: 20)
        .foregroundStyle(emphasized ? PulseDesignTokens.actionInk : PulseDesignTokens.ink)
        .background {
          Capsule()
            .fill(fill)
            .pulsePointerFeedback(isPressed: isPressed, isHovered: isHovered)
        }
        .overlay {
          Capsule()
            .strokeBorder(
              emphasized ? .clear : PulseDesignTokens.border.opacity(0.8),
              lineWidth: 0.6)
        }
        .contentShape(Capsule())
        .opacity(isEnabled ? 1 : 0.45)
        .pulseFocusAffordance(focused, shape: .capsule)
        .focusable(true)
        .focused($focused)
        .pulseDisableSystemFocusRing()
        .onHover { isHovered = $0 }
    }
  }
}

struct TaskPaper: ViewModifier {
  static let contentInset: CGFloat = 10
  var folded = false
  @Environment(\.pulsePaperOpacity) private var paperOpacity

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: 14)
    content
      .background(PulseDesignTokens.taskCardSurface.opacity(paperOpacity), in: shape)
      .overlay {
        shape.strokeBorder(PulseDesignTokens.border.opacity(0.75), lineWidth: 1)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
      }
  }
}

struct TaskPaperAddButton: View {
  let identifier: String
  var title: String = PulseLocalization.string("Add task")
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      HStack(spacing: 6) {
        Image(systemName: "plus")
          .font(.system(size: 12, weight: .semibold))
        Text(title)
          .font(.system(size: 13))
        Spacer(minLength: 0)
      }
      .foregroundStyle(PulseDesignTokens.muted)
      .padding(.horizontal, 10)
      .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
    }
    .buttonStyle(TaskCardAddButtonStyle())
    .help("Add task")
    .accessibilityLabel("Add task")
    .accessibilityIdentifier(identifier)
  }
}

private struct TaskCardAddButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    AddButtonBody(configuration: configuration)
  }

  private struct AddButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false
    @FocusState private var focused: Bool

    var body: some View {
      configuration.label
        .contentShape(RoundedRectangle(cornerRadius: 9))
        .background {
          RoundedRectangle(cornerRadius: 9)
            .fill(fill)
            .pulsePointerFeedback(isPressed: configuration.isPressed, isHovered: isHovered)
        }
        .opacity(isEnabled ? 1 : 0.45)
        .pulseFocusAffordance(focused, shape: .roundedRectangle(cornerRadius: 9))
        .focusable(true)
        .focused($focused)
        .pulseDisableSystemFocusRing()
        .onHover { isHovered = $0 }
    }

    private var fill: Color {
      if isEnabled && configuration.isPressed { return PulseDesignTokens.pressedFill }
      if isEnabled && isHovered { return PulseDesignTokens.hoverFill }
      return PulseDesignTokens.ink.opacity(0.035)
    }
  }
}

extension TodayTaskBridge {
  var pendingStatus: String {
    PulseLocalization.format(
      pendingCount == 1 ? "%lld change waiting to sync" : "%lld changes waiting to sync",
      pendingCount)
  }
}

extension TodayBridgeConnection {
  var todayTaskMessage: String {
    switch self {
    case .off: PulseLocalization.string("Not connected")
    case .waiting: PulseLocalization.string("Waiting for Obsidian")
    case .connected: PulseLocalization.string("Connected")
    case .sourceUnavailable:
      PulseLocalization.string("Obsidian could not read the Today Tasks sources.")
    case .protocolMismatch:
      PulseLocalization.string("Update Pulse or the Personal Dashboard plugin to sync.")
    case .storageUnavailable:
      PulseLocalization.string("Pulse could not access the local Obsidian sync files.")
    }
  }
}

extension TodayBridgeFailure {
  var todayTaskMessage: String {
    switch code {
    case .conflict:
      PulseLocalization.string("This task changed in Obsidian. Review it and try again.")
    case .expired: PulseLocalization.string("This change was queued on a previous day.")
    case .unsafeDelete:
      PulseLocalization.string("This task needs to be deleted in its source note.")
    case .invalid: PulseLocalization.string("Obsidian could not apply this change.")
    }
  }
}
