import AppKit
import SwiftUI

struct ClipHomeButton: View {
  @ObservedObject var clips: ClipController
  let open: () -> Void
  let configure: () -> Void

  var body: some View {
    let phase = clips.snapshot.phase
    let buttonPhase = phase.isActive ? phase : .idle
    let helpText = hoverTitle(for: buttonPhase)
    Button {
      if clips.snapshot.phase.isActive {
        open()
      } else if clips.hasWorkspace {
        clips.start()
      } else {
        configure()
      }
    } label: {
      PulseBusyGlyph(isBusy: phase.isActive) {
        Image(systemName: "scissors")
          .font(.system(size: 13.5, weight: .medium))
      }
      .foregroundStyle(phase.isActive ? PulseDesignTokens.accent : PulseDesignTokens.ink)
      .frame(width: 28, height: 28)
    }
    .buttonStyle(PulseIconButtonStyle(circular: true, isActive: phase.isActive))
    .help(helpText)
    .accessibilityLabel(buttonPhase.title)
    .accessibilityIdentifier("editRecordingButton")
    .contextMenu { Button("Last editing task", action: open) }
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["editRecordingButton": $0]
    }
  }

  private func hoverTitle(for phase: ClipPhase) -> String {
    guard phase == .idle else { return phase.title }
    return PulseLocalization.string("Edit recording · Downloads")
  }
}

struct ClipResultLink: View {
  @ObservedObject var clips: ClipController
  let open: () -> Void

  var body: some View {
    let state = clips.snapshot
    if state.phase == .noClip && state.folderURL == nil {
      Text(state.phase.title).font(.caption).foregroundStyle(PulseDesignTokens.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .pulsePaper(PulseDesignTokens.butterPaper)
        .padding(.horizontal, PulseDesignTokens.contentInset).padding(.bottom, 8)
    } else if !clips.isResultDone, state.phase != .idle {
      let title = state.phase.isActive ? state.activityTitle : state.phase.title
      HStack(spacing: 8) {
        Button(action: open) {
          VStack(spacing: 5) {
            HStack(spacing: 6) {
              Text(title)
                .lineLimit(1)
                .layoutPriority(1)
                .pulseContentFeedback(title)
              Spacer(minLength: 4)
              if state.phase.isActive {
                Text(state.stageLabel).monospacedDigit().foregroundStyle(PulseDesignTokens.muted)
              } else {
                Text(verbatim: state.source).lineLimit(1).truncationMode(.middle)
              }
              Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            if state.phase.isActive { ClipProgressBar(state: state) }
          }
          .frame(maxWidth: .infinity)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("openClipResultButton")
        if clips.canMarkResultDone {
          Button("Done") { clips.markResultDone(id: state.id) }
            .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
            .fixedSize()
            .accessibilityIdentifier("markClipResultDoneButton")
        }
      }
      .font(.caption)
      .padding(.horizontal, 8)
      .padding(.vertical, clips.canMarkResultDone ? 4 : 8)
      .pulsePaper(PulseDesignTokens.butterPaper)
      .padding(.horizontal, PulseDesignTokens.contentInset).padding(.bottom, 8)
    }
  }
}

private struct ClipProgressBar: View {
  let state: ClipSnapshot

  var body: some View {
    if let stage = state.stage {
      let color = state.phase == .failed || state.phase == .attention
        ? PulseDesignTokens.warning : PulseDesignTokens.accent
      HStack(spacing: 3) {
        ForEach(1...ClipSnapshot.stageCount, id: \.self) { index in
          Capsule().fill(PulseDesignTokens.ink.opacity(0.13))
            .overlay(alignment: .leading) {
              if index < stage || state.phase == .completed {
                Capsule().fill(color)
              } else if index == stage {
                // Half a segment marks the current stage. Only verified drafts fill the last one.
                GeometryReader { proxy in
                  Capsule().fill(color).frame(width: proxy.size.width / 2)
                }
              }
            }
        }
      }
      .frame(height: 4)
      .accessibilityHidden(true)
    }
  }
}

private struct ClipRecentActivity: View {
  let entries: [ClipActivity]
  let state: ClipSnapshot

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Recent activity").font(.caption.weight(.semibold)).foregroundStyle(PulseDesignTokens.muted)
      if !state.phase.isActive {
        row(at: state.updated, title: state.phase.title)
      }
      let history = entries.suffix(state.phase.isActive ? 5 : 4).reversed()
      ForEach(Array(history.enumerated()), id: \.offset) { _, entry in
        row(at: entry.at, title: entry.title)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .textSelection(.enabled)
  }

  private func row(at timestamp: TimeInterval, title: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 10) {
      Text(Date(timeIntervalSince1970: timestamp), format: .dateTime.hour().minute().second())
        .monospacedDigit().foregroundStyle(PulseDesignTokens.muted)
      Text(title).fixedSize(horizontal: false, vertical: true)
    }
    .font(.system(size: PulseDesignTokens.caption))
  }
}

struct ClipDetailView: View {
  @ObservedObject var clips: ClipController
  let openSettings: () -> Void

  var body: some View {
    let state = clips.snapshot
    ScrollView {
      VStack(alignment: .leading, spacing: 12) {
        PulseSection(
          title: state.phase.title, symbol: "scissors", paper: PulseDesignTokens.butterPaper
        ) {
          if !state.source.isEmpty {
            Text(state.source).font(.body.weight(.medium)).textSelection(.enabled)
          }
          if let model = state.model, let effort = state.effort {
            Text(verbatim: "\(model) · \(effort)").font(.caption).foregroundStyle(PulseDesignTokens.muted)
          }
          if state.stage != nil {
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                if state.phase.isActive {
                  Text(state.activityTitle)
                    .font(.subheadline.weight(.medium))
                    .pulseContentFeedback(state.activity)
                } else {
                  Text(PulseLocalization.format("Elapsed %@",
                    String(format: "%d:%02d", state.elapsed / 60, state.elapsed % 60)))
                    .font(.caption).monospacedDigit()
                }
                Spacer(minLength: 4)
                Text(state.stageLabel).font(.caption).monospacedDigit().foregroundStyle(PulseDesignTokens.muted)
              }
              ClipProgressBar(state: state)
            }
          }
          if state.phase.isActive {
            TimelineView(.periodic(from: .now, by: 1)) { timeline in
              let elapsed = max(0, Int(timeline.date.timeIntervalSince1970 - state.started))
              let silent = max(0, Int(timeline.date.timeIntervalSince1970 - state.updated))
              HStack(spacing: 8) {
                Text(
                  PulseLocalization.format(
                    "Elapsed %@",
                    String(format: "%d:%02d", elapsed / 60, elapsed % 60)))
                if silent >= 60 {
                  Text(PulseLocalization.format("Last activity %lld min ago", Int64(silent / 60)))
                }
              }.font(.caption).foregroundStyle(PulseDesignTokens.muted).monospacedDigit()
            }
          }
          if let detail = state.detail, !detail.isEmpty {
            Text(PulseLocalization.string(detail)).font(.callout).textSelection(.enabled)
              .pulseContentFeedback(detail)
          }
        }
        if let entries = state.recent, !entries.isEmpty {
          ClipRecentActivity(entries: entries, state: state)
            .padding(12)
            .pulsePaper()
        }
        ForEach(state.platforms, id: \.platform) { draft in
          VStack(alignment: .leading, spacing: 3) {
            HStack {
              Text(PulseLocalization.string(draft.platform)).fontWeight(.medium)
              Spacer()
              Text(PulseLocalization.string("clip." + draft.status))
                .foregroundStyle(
                  draft.status == "saved_verified"
                    ? PulseDesignTokens.success : PulseDesignTokens.muted
                )
                .pulseContentFeedback(draft.status)
            }
            if !draft.detail.isEmpty {
              Text(PulseLocalization.string(draft.detail)).font(.caption).foregroundStyle(
                .secondary)
            }
          }
          .padding(12)
          .pulsePaper()
        }
        let result = state.folderURL != nil ? state : clips.previousResult
        if let result {
          if result.id != state.id {
            Text("Previous result").font(.caption).foregroundStyle(PulseDesignTokens.muted)
          }
          HStack {
            if let folder = result.folderURL {
              Button("Open work folder") { NSWorkspace.shared.open(folder) }
                .buttonStyle(PulseActionButtonStyle())
            }
            if let review = result.reviewURL {
              Button("View review page") { NSWorkspace.shared.open(review) }
                .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
            }
          }
        }
        if state.phase == .failed || !clips.hasWorkspace {
          Button("Editing settings", action: openSettings)
            .buttonStyle(PulseActionButtonStyle())
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading).padding(PulseDesignTokens.contentInset)
    }.accessibilityIdentifier("clipTaskDetails")
  }
}

struct ClipSettingsView: View {
  private static let customModelTag = "__pulse_custom_model__"

  @ObservedObject var clips: ClipController
  @State private var isChoosingWorkspace = false
  @State private var usesCustomModelInput = false

  var body: some View {
    let models = clips.availableModels
    let efforts = clips.availableEfforts(for: clips.model)
    let isDetecting = clips.catalogState == .detecting
    VStack(alignment: .leading, spacing: 16) {
      codexStatusRow(isDetecting: isDetecting)
      Divider()
      modelSection(models: models)
      effortSection(options: efforts)
      Divider()
      HStack {
        Text("Editing workspace")
        Spacer()
        Button("Choose folder…", action: chooseWorkspace)
          .buttonStyle(PulseActionButtonStyle())
          .disabled(isChoosingWorkspace)
      }
      if !clips.workspace.isEmpty {
        Text(verbatim: clips.workspace).font(.callout).textSelection(.enabled)
      }
      if !clips.hasWorkspace {
        Text("Choose a workspace containing the editing skill.").font(.callout).foregroundStyle(
          .secondary)
      } else {
        Text("Finished work is saved in the workspace’s output folder.").font(.callout)
          .foregroundStyle(.secondary)
      }
    }
    .task { await clips.refreshCodexModelsIfNeeded(retryIfUnavailable: true) }
  }

  private func codexStatusRow(isDetecting: Bool) -> some View {
    HStack(alignment: .center, spacing: 10) {
      CodexProviderIcon(size: 22)
      VStack(alignment: .leading, spacing: 2) {
        switch clips.catalogState {
        case .idle:
          Text("Local Codex")
            .font(.system(size: PulseDesignTokens.label, weight: .semibold))
          Text("Waiting to detect local Codex CLI.")
            .font(.system(size: PulseDesignTokens.caption))
            .foregroundStyle(PulseDesignTokens.muted)
        case .detecting:
          HStack(spacing: 6) {
            Text("Local Codex")
              .font(.system(size: PulseDesignTokens.label, weight: .semibold))
            ProgressView().controlSize(.mini)
          }
          Text("Detecting available models and reasoning efforts…")
            .font(.system(size: PulseDesignTokens.caption))
            .foregroundStyle(PulseDesignTokens.muted)
        case .loaded(let catalog):
          HStack(spacing: 6) {
            Text("Local Codex")
              .font(.system(size: PulseDesignTokens.label, weight: .semibold))
            Text(modelCountLabel(catalog.models.count))
              .font(.system(size: 11, weight: .medium))
              .foregroundStyle(PulseDesignTokens.success)
              .padding(.horizontal, 6)
              .padding(.vertical, 2)
              .background(PulseDesignTokens.success.opacity(0.12), in: Capsule())
          }
          Text(verbatim: (catalog.binaryPath as NSString).abbreviatingWithTildeInPath)
            .font(.system(size: PulseDesignTokens.caption))
            .foregroundStyle(PulseDesignTokens.muted)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(catalog.binaryPath)
        case .unavailable(let message):
          Text("Local Codex unavailable")
            .font(.system(size: PulseDesignTokens.label, weight: .semibold))
            .foregroundStyle(PulseDesignTokens.warning)
          Text(message)
            .font(.system(size: PulseDesignTokens.caption))
            .foregroundStyle(PulseDesignTokens.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      .accessibilityElement(children: .combine)
      .accessibilityIdentifier("codexDetectionStatus")
      Spacer(minLength: 8)
      Button {
        Task { await clips.refreshCodexModels(force: true) }
      } label: {
        Image(systemName: "arrow.clockwise")
          .font(.system(size: 12.5, weight: .medium))
          .frame(width: 28, height: 28)
      }
      .buttonStyle(PulseIconButtonStyle())
      .disabled(isDetecting)
      .help("Redetect Codex models")
      .accessibilityLabel("Redetect Codex models")
      .accessibilityIdentifier("refreshCodexModelsButton")
    }
  }

  @ViewBuilder
  private func modelSection(models: [CodexModelInfo]) -> some View {
    let trimmed = clips.model.trimmingCharacters(in: .whitespacesAndNewlines)
    let matchedModel = models.first(where: { $0.id == trimmed })
    let defaultID = preferredDefaultModelID(in: models)

    VStack(alignment: .leading, spacing: 6) {
      if !models.isEmpty {
        Picker(
          "Model",
          selection: Binding(
            get: { usesCustomModelInput ? Self.customModelTag : clips.model },
            set: { selection in
              if selection == Self.customModelTag {
                usesCustomModelInput = true
              } else {
                usesCustomModelInput = false
                clips.selectModel(selection)
              }
            }
          )
        ) {
          ForEach(models) { item in
            Text(verbatim: modelLabel(for: item, defaultID: defaultID)).tag(item.id)
          }
          if !usesCustomModelInput, !trimmed.isEmpty, matchedModel == nil {
            Divider()
            Text(PulseLocalization.format("%@ (Custom)", clips.model)).tag(clips.model)
          }
          Divider()
          Text("Custom model ID…").tag(Self.customModelTag)
        }
        .accessibilityIdentifier("clipModelPicker")
      }

      if models.isEmpty || usesCustomModelInput {
        LabeledContent(models.isEmpty ? "Model" : "Model ID") {
          TextField("Model ID", text: $clips.model)
            .textFieldStyle(.roundedBorder)
            .frame(maxWidth: 240)
            .accessibilityIdentifier("clipCustomModelField")
        }
      } else if let matchedModel {
        let subtitle =
          matchedModel.description.isEmpty
          ? matchedModel.id
          : "\(matchedModel.id) · \(matchedModel.description)"
        Text(verbatim: subtitle)
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func effortSection(options: [CodexReasoningOption]) -> some View {
    let selectedOption = options.first(where: { $0.effort == clips.effort })
    return VStack(alignment: .leading, spacing: 6) {
      Picker("Reasoning effort", selection: $clips.effort) {
        ForEach(options, id: \.effort) { option in
          Text(verbatim: effortDisplayTitle(option.effort)).tag(option.effort)
        }
        if !clips.effort.isEmpty, selectedOption == nil {
          Text(verbatim: clips.effort).tag(clips.effort)
        }
      }
      .accessibilityIdentifier("clipEffortPicker")
      if let description = selectedOption?.description, !description.isEmpty {
        Text(verbatim: description)
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  private func preferredDefaultModelID(in models: [CodexModelInfo]) -> String? {
    if let configured = clips.detectedCatalog?.configuredModel,
      models.contains(where: { $0.id == configured })
    {
      return configured
    }
    return models.first(where: \.isDefault)?.id ?? models.first?.id
  }

  private func modelLabel(for model: CodexModelInfo, defaultID: String?) -> String {
    guard model.id == defaultID else { return model.displayName }
    return PulseLocalization.format("%@ (Default)", model.displayName)
  }

  private func modelCountLabel(_ count: Int) -> String {
    count == 1
      ? PulseLocalization.string("1 model")
      : PulseLocalization.format("%lld models", Int64(count))
  }

  private func effortDisplayTitle(_ effort: String) -> String {
    let key = "clip.effort.\(effort)"
    let localized = PulseLocalization.string(key)
    return localized == key ? effort : localized
  }

  private func chooseWorkspace() {
    guard !isChoosingWorkspace else { return }
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = false
    if !clips.workspace.isEmpty { panel.directoryURL = URL(fileURLWithPath: clips.workspace) }
    isChoosingWorkspace = true
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window) { finishWorkspaceSelection($0, panel: panel) }
    } else {
      panel.begin { finishWorkspaceSelection($0, panel: panel) }
    }
  }

  private func finishWorkspaceSelection(_ response: NSApplication.ModalResponse, panel: NSOpenPanel)
  {
    isChoosingWorkspace = false
    if response == .OK, let url = panel.url { clips.workspace = url.path }
  }
}
