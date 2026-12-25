import AppKit
import SwiftUI

struct ResourceRanking {
  var grouped = true
  var metric = ResourceMetric.cpu
  var descending = true
  var expanded = Set<ResourceIdentity>()
  var search = ""

  struct Item: Identifiable {
    struct Key: Hashable {
      let identity: ResourceIdentity
      let isChild: Bool
    }
    var id: Key { Key(identity: target.id, isChild: isChild) }
    let target: ResourceProcess
    let name: String
    let usage: ResourceUsage
    let isChild: Bool
    let open: Bool?
  }

  func items(in frame: ResourceFrame) -> [Item] {
    let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
    func matches(_ name: String, _ target: ResourceProcess) -> Bool {
      query.isEmpty || String(target.id.pid) == query
        || name.localizedCaseInsensitiveContains(query)
    }
    func precedes(_ a: ResourceUsage, _ b: ResourceUsage, _ pidA: Int32, _ pidB: Int32) -> Bool {
      let left = metric.value(a)
      let right = metric.value(b)
      if left == right { return pidA < pidB }
      guard let left else { return false }
      guard let right else { return true }
      return descending ? left > right : left < right
    }
    var result = [Item]()
    let groups = frame.rows(grouped: grouped).sorted {
      precedes($0.usage, $1.usage, $0.id.pid, $1.id.pid)
    }
    for row in groups {
      let showAll = matches(row.name, row.target)
      let members = showAll ? row.children : row.children.filter { matches($0.name, $0) }
      guard showAll || !members.isEmpty else { continue }
      let open = expanded.contains(row.id) || !showAll
      result.append(
        Item(
          target: row.target, name: row.name, usage: row.usage,
          isChild: false, open: members.isEmpty || !showAll ? nil : open))
      if open {
        for p in members.sorted(by: { precedes($0.usage, $1.usage, $0.id.pid, $1.id.pid) }) {
          result.append(Item(target: p, name: p.name, usage: p.usage, isChild: true, open: nil))
        }
      }
    }
    return result
  }
}

struct ResourceRankingView: View {
  let frame: ResourceFrame
  let historical: Bool
  @Binding var ranking: ResourceRanking
  let highlight: ResourceIdentity?
  @ObservedObject var controller: ResourceController
  let locate: (ResourceProcess) -> Void
  let quit: (ResourceProcess) -> Void

  var body: some View {
    let items = ranking.items(in: frame)
    VStack(spacing: 0) {
      header
      Rectangle().fill(PulseDesignTokens.border).frame(height: 1)
      if items.isEmpty {
        Text(PulseLocalization.string("No matching tasks"))
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollViewReader { proxy in
          ScrollView {
            LazyVStack(spacing: 0) {
              ForEach(items) { item in
                ResourceRankingRow(
                  item: item, historical: historical, controller: controller,
                  highlighted: item.target.id == highlight && !historical,
                  toggle: {
                    let id = item.target.id
                    if !ranking.expanded.insert(id).inserted { ranking.expanded.remove(id) }
                  }, locate: locate, quit: quit)
              }
            }
          }
          .onChange(of: highlight) { id in
            if let id {
              proxy.scrollTo(
                ResourceRanking.Item.Key(identity: id, isChild: false), anchor: .center)
            }
          }
          .onAppear {
            if let highlight {
              proxy.scrollTo(
                ResourceRanking.Item.Key(identity: highlight, isChild: false), anchor: .center)
            }
          }
          .onChange(of: ranking.search) { _ in
            if highlight == nil, let first = items.first { proxy.scrollTo(first.id, anchor: .top) }
          }
          .onChange(of: ranking.metric) { _ in
            if highlight == nil, let first = items.first { proxy.scrollTo(first.id, anchor: .top) }
          }
        }
      }
    }
    .clipShape(RoundedRectangle(cornerRadius: PulseDesignTokens.cornerMedium))
    .pulsePaper(PulseDesignTokens.surface, radius: PulseDesignTokens.cornerMedium)
  }

  private var header: some View {
    HStack(spacing: 0) {
      Text(PulseLocalization.string("Name"))
        .padding(.leading, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
      ForEach(ResourceMetric.allCases, id: \.self) { metric in
        Button {
          ranking.descending = ranking.metric == metric ? !ranking.descending : true
          ranking.metric = metric
        } label: {
          HStack(spacing: 3) {
            if ranking.metric == metric {
              Image(systemName: ranking.descending ? "chevron.down" : "chevron.up")
                .font(.system(size: 8, weight: .bold))
            }
            Text(PulseLocalization.string(metric.rawValue))
          }
          .foregroundStyle(
            ranking.metric == metric ? PulseDesignTokens.accent : PulseDesignTokens.muted
          )
          .frame(width: metric.columnWidth, height: 22, alignment: .trailing)
          .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(PulseLocalization.string(metric.note))
        .accessibilityIdentifier("resourceSort.\(metric.rawValue)")
      }
      Color.clear.frame(width: 73, height: 1)
    }
    .font(.system(size: 11, weight: .semibold))
    .foregroundStyle(PulseDesignTokens.muted)
    .padding(.horizontal, 6).frame(height: 25)
    .background(PulseDesignTokens.secondarySurface.opacity(0.65))
  }
}

extension ResourceMetric {
  fileprivate var columnWidth: CGFloat {
    switch self {
    case .cpu: 57
    case .memory: 70
    case .disk, .network: 87
    }
  }
}

private struct ResourceRankingRow: View {
  let item: ResourceRanking.Item
  let historical: Bool
  @ObservedObject var controller: ResourceController
  let highlighted: Bool
  let toggle: () -> Void
  let locate: (ResourceProcess) -> Void
  let quit: (ResourceProcess) -> Void
  @State private var hovered = false

  private var target: ResourceProcess { item.target }
  private var subtitle: String {
    let pid = "PID \(target.id.pid)"
    guard !target.isApp, !item.isChild, let app = target.app else { return pid }
    return "\(pid) · \(app.name)"
  }

  var body: some View {
    HStack(spacing: 0) {
      title.frame(maxWidth: .infinity, alignment: .leading)
      Text(verbatim: ResourceFormat.percent(item.usage.cpu))
        .frame(width: ResourceMetric.cpu.columnWidth, alignment: .trailing)
      Text(verbatim: ResourceFormat.bytes(item.usage.memory))
        .frame(width: ResourceMetric.memory.columnWidth, alignment: .trailing)
      rate(item.usage.read, item.usage.written, .disk)
      rate(item.usage.download, item.usage.upload, .network)
      operation.frame(width: 62, alignment: .trailing).padding(.trailing, 11)
    }
    .lineLimit(1)
    .font(.system(size: 11.5, weight: .medium))
    .monospacedDigit()
    .padding(.horizontal, 6)
    .frame(height: 40)
    .background(
      highlighted
        ? PulseDesignTokens.selectedFill.opacity(0.65)
        : hovered ? PulseDesignTokens.hoverFill : .clear
    )
    .overlay(alignment: .bottom) {
      Rectangle().fill(PulseDesignTokens.border.opacity(0.65)).frame(height: 0.5)
        .padding(.horizontal, 8).allowsHitTesting(false)
    }
    .onHover { hovered = $0 }
    .accessibilityElement(children: .contain)
    .accessibilityIdentifier("resourceRow.\(target.id.pid)")
  }

  private var title: some View {
    HStack(spacing: 5) {
      if let open = item.open {
        Button(action: toggle) {
          Image(systemName: open ? "chevron.down" : "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .frame(width: 16, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PulseLocalization.format("Expand or collapse %@", item.name))
      } else {
        Color.clear.frame(width: item.isChild ? 30 : 16, height: 1)
      }
      if let icon = appIcon {
        Image(nsImage: icon).resizable().frame(width: 23, height: 23)
      } else {
        Image(systemName: target.isApp ? "app" : "terminal")
          .font(.system(size: 12)).frame(width: 22, height: 22)
          .foregroundStyle(PulseDesignTokens.muted)
          .background(PulseDesignTokens.secondarySurface, in: RoundedRectangle(cornerRadius: 5))
      }
      VStack(alignment: .leading, spacing: 1) {
        HStack(spacing: 3) {
          Text(verbatim: item.name).font(.system(size: 12, weight: .medium))
            .truncationMode(.middle)
          if item.usage.partial {
            Image(systemName: "info.circle").foregroundStyle(PulseDesignTokens.muted)
              .help(PulseLocalization.string("Partial total. Some process data is unavailable."))
          }
        }
        Text(verbatim: subtitle).font(.system(size: 10)).foregroundStyle(PulseDesignTokens.muted)
      }
    }
    .help([item.name, target.path, subtitle].filter { !$0.isEmpty }.joined(separator: "\n"))
  }

  @MainActor private static let icons = NSCache<NSString, NSImage>()
  private var appIcon: NSImage? {
    guard controller.allowsLiveAccess, target.isApp, let bundle = target.app?.bundleID else {
      return nil
    }
    if let image = Self.icons.object(forKey: bundle as NSString) { return image }
    guard let application = NSRunningApplication(processIdentifier: target.id.pid),
      application.bundleIdentifier == bundle, let image = application.icon
    else { return nil }
    Self.icons.countLimit = 96
    Self.icons.setObject(image, forKey: bundle as NSString)
    return image
  }

  private func rate(_ incoming: Double?, _ outgoing: Double?, _ metric: ResourceMetric) -> some View
  {
    VStack(alignment: .trailing, spacing: 1) {
      Text(verbatim: "↓ " + ResourceFormat.bytes(incoming, rate: true))
      Text(verbatim: "↑ " + ResourceFormat.bytes(outgoing, rate: true))
        .foregroundStyle(PulseDesignTokens.muted)
    }
    .font(.system(size: 10.5)).minimumScaleFactor(0.8)
    .frame(width: metric.columnWidth, alignment: .trailing)
    .help(PulseLocalization.string(metric == .disk ? "↓ Read  ↑ Write" : "↓ Download  ↑ Upload"))
  }

  @ViewBuilder private var operation: some View {
    if historical {
      if let current = controller.live(target.id), target.matchesLive(current) {
        Button(PulseLocalization.string("Locate")) { locate(target) }
          .controlSize(.small)
          .accessibilityLabel(PulseLocalization.format("Locate %@ in Live", item.name))
      } else {
        Text(PulseLocalization.string("Not found")).foregroundStyle(PulseDesignTokens.muted)
          .font(.system(size: 10))
          .help(PulseLocalization.string("No matching instance. The task may have exited."))
      }
    } else if let reason = controller.restriction(target) {
      Image(systemName: "lock").foregroundStyle(PulseDesignTokens.muted)
        .frame(width: 35, height: 24)
        .help(PulseLocalization.string(reason))
        .accessibilityLabel(PulseLocalization.string(reason))
    } else {
      Button(PulseLocalization.string(target.isApp ? "Quit" : "End")) { quit(target) }
        .controlSize(.small)
        .accessibilityIdentifier("resourceQuit.\(target.id.pid)")
        .disabled(controller.action?.pending == true)
    }
  }
}

extension ResourceAction {
  var pending: Bool {
    switch self {
    case .waiting, .unresponsive: true
    case .failed, .exited: false
    }
  }
}
