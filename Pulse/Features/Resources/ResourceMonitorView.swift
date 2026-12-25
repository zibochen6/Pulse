import SwiftUI

struct ResourceMonitorView: View {
  @ObservedObject var controller: ResourceController
  @Environment(\.pulseHasWindowTitlebar) private var hasWindowTitlebar
  @State private var ranking = ResourceRanking()
  @State private var selection: UInt64?
  @State private var highlight: ResourceRanking.Item.Key?
  @State private var confirmation: Prompt?
  @State private var failedToLocate = false

  private var displayed: ResourceFrame? {
    if let selection { return controller.history.first { $0.id == selection } }
    return controller.latest
  }

  var body: some View {
    VStack(spacing: 9) {
      heading
      let frame = displayed
      HStack(spacing: 7) {
        ForEach(ResourceMetric.allCases, id: \.self) { metric in
          ResourceMetricCard(metric: metric, frame: frame, selected: metric == ranking.metric) {
            highlight = nil
            ranking.metric = metric
            ranking.descending = true
          }
        }
      }
      ResourceTimelineView(
        points: controller.history.map {
          .init(id: $0.id, date: $0.date, value: ranking.metric.value($0.usage), gap: $0.gap)
        }, metric: ranking.metric, selection: $selection)
      filters
      if let frame {
        ResourceRankingView(
          frame: frame, historical: selection != nil, ranking: $ranking,
          highlight: $highlight, controller: controller, locate: locate,
          quit: { confirmation = Prompt(target: $0, force: false) })
      } else {
        Text(
          PulseLocalization.string(
            selection == nil
              ? "Collecting samples…"
              : "This sample expired. Pick another point or return to Live.")
        )
        .font(.system(size: 13)).foregroundStyle(PulseDesignTokens.muted)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .pulsePaper()
      }
      footer
    }
    .padding(.horizontal, 18)
    .padding(.top, hasWindowTitlebar ? 10 : 17)
    .padding(.bottom, 10)
    .foregroundStyle(PulseDesignTokens.ink)
    .onAppear { controller.setVisible(true) }
    .onDisappear { controller.setVisible(false) }
    .onChange(of: controller.liveRequest) { _ in
      selection = nil
      highlight = nil
      failedToLocate = false
      confirmation = nil
      ranking.search = ""
    }
    .onChange(of: selection) { value in
      if value != nil {
        highlight = nil
        confirmation = nil
      }
      failedToLocate = false
    }
    .alert(item: $confirmation) { prompt in
      prompt.alert {
        guard selection == nil else { return }
        controller.request(prompt.target, force: prompt.force)
      }
    }
  }

  private var heading: some View {
    HStack(spacing: 4) {
      Text(PulseLocalization.string("Resource Monitor"))
        .font(.system(size: 25, weight: .bold)).tracking(-0.55)
        .accessibilityAddTraits(.isHeader)
      Spacer()
      PulsePillTab(title: PulseLocalization.string("Live"), isSelected: selection == nil) {
        selection = nil
      }.fixedSize().accessibilityIdentifier("resourceLive")
      PulsePillTab(title: PulseLocalization.string("Last 5 minutes"), isSelected: selection != nil)
      {
        selection = controller.history.last?.id
      }.fixedSize().disabled(controller.history.isEmpty).accessibilityIdentifier("resourceHistory")
    }
  }

  private var filters: some View {
    HStack(spacing: 4) {
      ForEach([true, false], id: \.self) { grouped in
        PulsePillTab(
          title: PulseLocalization.string(grouped ? "Apps" : "All processes"),
          isSelected: ranking.grouped == grouped
        ) {
          ranking.grouped = grouped
          highlight = nil
        }
        .fixedSize()
        .accessibilityIdentifier(grouped ? "resourceApps" : "resourceProcesses")
      }
      Spacer()
      HStack(spacing: 6) {
        Image(systemName: "magnifyingglass").foregroundStyle(PulseDesignTokens.muted)
        TextField(
          PulseLocalization.string("Name or PID"),
          text: Binding(
            get: { ranking.search },
            set: {
              highlight = nil
              ranking.search = $0
            })
        )
        .textFieldStyle(.plain).accessibilityIdentifier("resourceSearch")
        if !ranking.search.isEmpty {
          Button {
            highlight = nil
            ranking.search = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
          }
          .buttonStyle(.plain).foregroundStyle(PulseDesignTokens.muted)
          .accessibilityLabel(PulseLocalization.string("Clear search"))
        }
      }
      .font(.system(size: 12))
      .padding(.horizontal, 9)
      .frame(width: 182, height: 27)
      .pulsePaper(PulseDesignTokens.taskCardSurface, radius: PulseDesignTokens.cornerSmall)
    }
  }

  private var footer: some View {
    HStack(spacing: 6) {
      if failedToLocate {
        Text(PulseLocalization.string("No matching instance. The task may have exited."))
        Spacer()
        dismiss { failedToLocate = false }
      } else if selection == nil, let status = controller.action {
        switch status {
        case .waiting(let p):
          PulseBusyGlyph(isBusy: true) { Image(systemName: "clock") }
          Text(PulseLocalization.format("Waiting for “%@” to exit…", p.name))
          Spacer()
        case .unresponsive(let p):
          Text(PulseLocalization.format("“%@” is still running.", p.name))
          Spacer()
          Button(PulseLocalization.string("Force Quit"), role: .destructive) {
            confirmation = Prompt(target: p, force: true)
          }.controlSize(.small)
          Button(PulseLocalization.string("Cancel")) { controller.dismissAction() }
            .controlSize(.small)
        case .failed(let key):
          Text(PulseLocalization.string(key)).foregroundStyle(PulseDesignTokens.destructive)
          Spacer()
          dismiss { controller.dismissAction() }
        case .exited(let name):
          Text(PulseLocalization.format("“%@” exited.", name))
          Spacer()
          dismiss { controller.dismissAction() }
        }
      } else {
        Image(systemName: "info.circle")
        Text(note).lineLimit(2).minimumScaleFactor(0.85)
        Spacer(minLength: 0)
      }
    }
    .font(.system(size: 11))
    .foregroundStyle(PulseDesignTokens.muted)
    .frame(height: 27)
  }

  private var note: String {
    let title = PulseLocalization.string(ranking.metric.note)
    switch ranking.metric {
    case .network:
      guard let updated = displayed?.networkUpdated else {
        return title + " · " + PulseLocalization.string("Unavailable")
      }
      return title + " · "
        + PulseLocalization.format("Last network sample at %@", ResourceFormat.time(updated))
    case .memory:
      return ResourceFormat.bytes(displayed?.usage.memory) + " / "
        + ResourceFormat.bytes(ResourceFormat.capacity)
        + " · " + PulseLocalization.string("Select a point to see the ranking at that time.")
    default: return title
    }
  }

  private func dismiss(_ action: @escaping () -> Void) -> some View {
    Button(action: action) { Image(systemName: "xmark") }
      .buttonStyle(PulseIconButtonStyle()).accessibilityLabel(PulseLocalization.string("Dismiss"))
  }

  private func locate(_ target: ResourceProcess) {
    guard let current = controller.live(target.id), target.matchesLive(current) else {
      failedToLocate = true
      return
    }
    ranking.search = ""
    ranking.grouped = false
    selection = nil
    highlight = .init(identity: current.id, isChild: false)
  }

  private struct Prompt: Identifiable {
    let id = UUID()
    let target: ResourceProcess
    let force: Bool

    func alert(_ confirm: @escaping () -> Void) -> Alert {
      let title = force ? "Force quit “%@”?" : target.isApp ? "Quit “%@”?" : "End “%@”?"
      let details =
        force
        ? "Unsaved changes may be lost. This action cannot be undone."
        : target.isApp
          ? "This requests that the entire app quit. Save your work first."
          : "Ending this process may interrupt its current task and lose unsaved changes."
      let action = force ? "Force Quit" : target.isApp ? "Quit" : "End"
      let name = target.displayName
      let source = [
        target.app?.name, "PID \(target.id.pid)", target.path.isEmpty ? nil : target.path,
      ]
      .compactMap { $0 }.joined(separator: " · ")
      return Alert(
        title: Text(PulseLocalization.format(title, name)),
        message: Text(verbatim: source + "\n\n" + PulseLocalization.string(details)),
        primaryButton: .destructive(Text(PulseLocalization.string(action)), action: confirm),
        secondaryButton: .cancel(Text(PulseLocalization.string("Cancel"))))
    }
  }
}
