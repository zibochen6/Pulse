import AppKit
import SwiftUI

struct ResourceRanking: Equatable {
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
    var available = true

    // Held slots carry identity only. Never leave an old reading or a live
    // action in the place of an exited process.
    var placeholder: Item {
      let empty = ResourceUsage(
        cpu: nil, memory: nil, read: nil, written: nil, download: nil, upload: nil)
      return Item(
        target: ResourceProcess(
          id: target.id, name: target.name, path: target.path, app: target.app, usage: empty),
        name: name, usage: empty, isChild: isChild, open: nil, available: false)
    }
  }

  func items(in frame: ResourceFrame, retaining order: ResourceRankOrder? = nil, held: Bool = false)
    -> [Item]
  {
    if let order, order.ranking == self, !order.shouldRefresh(at: frame.id, held: held) {
      // Slot matching consumes keys, not positions. Keep the current readings
      // and membership checks, but skip both group and child sorts.
      return order.updatingValues(from: makeItems(in: frame, sorted: false))
    }
    return makeItems(in: frame, sorted: true)
  }

  fileprivate func makeItems(
    in frame: ResourceFrame, sorted: Bool, parent: ResourceIdentity? = nil
  ) -> [Item] {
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
    var groups = frame.rows(grouped: grouped)
    if sorted && parent == nil {
      groups.sort { precedes($0.usage, $1.usage, $0.id.pid, $1.id.pid) }
    }
    for row in groups where parent == nil || row.id == parent {
      let showAll = matches(row.name, row.target)
      var members = showAll ? row.children : row.children.filter { matches($0.name, $0) }
      guard showAll || !members.isEmpty else { continue }
      let open = expanded.contains(row.id) || !showAll
      result.append(
        Item(
          target: row.target, name: row.name, usage: row.usage,
          isChild: false, open: members.isEmpty || !showAll ? nil : open))
      if open {
        if sorted {
          members.sort { precedes($0.usage, $1.usage, $0.id.pid, $1.id.pid) }
        }
        for p in members {
          result.append(Item(target: p, name: p.name, usage: p.usage, isChild: true, open: nil))
        }
      }
    }
    return result
  }
}

struct ResourceRankOrder {
  let timestamp: UInt64
  let ranking: ResourceRanking
  private let slots: [ResourceRanking.Item]

  init(_ items: [ResourceRanking.Item], ranking: ResourceRanking, timestamp: UInt64) {
    self.timestamp = timestamp
    self.ranking = ranking
    slots = items.map(\.placeholder)
  }

  func shouldRefresh(at time: UInt64, held: Bool) -> Bool {
    !held && time >= timestamp && time - timestamp >= 5_000
  }

  // A disclosure changes only its own child rows. Sorting everything again here
  // would immediately move the parent away from the pointer.
  func toggling(_ parent: ResourceIdentity, in frame: ResourceFrame) -> ResourceRankOrder {
    var next = ranking
    let opening = next.expanded.insert(parent).inserted
    if !opening { next.expanded.remove(parent) }
    var rows = slots.filter { !$0.isChild || $0.target.app?.id != parent }
    if opening, let index = rows.firstIndex(where: { !$0.isChild && $0.target.id == parent }) {
      let existing = Set(rows.map(\.id))
      let children = next.makeItems(in: frame, sorted: true, parent: parent).filter {
        $0.isChild && $0.target.app?.id == parent && !existing.contains($0.id)
      }
      rows.insert(contentsOf: children, at: index + 1)
    }
    return ResourceRankOrder(rows, ranking: next, timestamp: timestamp)
  }

  func updatingValues(from items: [ResourceRanking.Item]) -> [ResourceRanking.Item] {
    let byKey = Dictionary(uniqueKeysWithValues: items.indices.lazy.map { (items[$0].id, $0) })
    return slots.map { slot in
      guard let index = byKey[slot.id] else { return slot }
      let current = items[index]
      guard current.target.name == slot.target.name, current.target.path == slot.target.path,
        current.target.app?.id == slot.target.app?.id,
        current.target.app?.bundleID == slot.target.app?.bundleID
      else { return slot }
      return current
    }
  }
}

struct ResourceRankingView: View {
  let frame: ResourceFrame
  let historical: Bool
  @Binding var ranking: ResourceRanking
  @Binding var highlight: ResourceRanking.Item.Key?
  @State private var hovering = false
  @State private var order: ResourceRankOrder?
  @ObservedObject var controller: ResourceController
  let locate: (ResourceProcess) -> Void
  let quit: (ResourceProcess) -> Void

  var body: some View {
    let items = ranking.items(in: frame, retaining: historical ? nil : order, held: held)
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
                  highlighted: item.id == highlight && !historical,
                  select: {
                    guard !historical else { return }
                    highlight = highlight == item.id ? nil : item.id
                  },
                  toggle: {
                    highlight = nil
                    let id = item.target.id
                    if !historical, let order {
                      let updated = order.toggling(id, in: frame)
                      self.order = updated
                      ranking = updated.ranking
                    } else if !ranking.expanded.insert(id).inserted {
                      ranking.expanded.remove(id)
                    }
                  }, locate: locate, quit: quit)
              }
            }
          }
          .onChange(of: historical) { past in
            if !past, let highlight { proxy.scrollTo(highlight, anchor: .center) }
          }
          .onAppear {
            if let highlight {
              proxy.scrollTo(highlight, anchor: .center)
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
    .onHover { hovering = $0 }
    .onAppear { refresh(items) }
    .onDisappear {
      hovering = false
      order = nil
    }
    .onChange(of: historical) { _ in refresh(items) }
    .onChange(of: ranking) { value in
      if order?.ranking != value { refresh(items) }
    }
    .onChange(of: frame.id) { time in
      if order?.shouldRefresh(at: time, held: held) == true { refresh(items) }
    }
    .onChange(of: held) { holding in
      // Releasing a hold always resumes sorting, even within the five-second window.
      if !holding && !historical { refresh(ranking.items(in: frame)) }
    }
  }

  private var held: Bool {
    !historical && (hovering || highlight != nil || controller.action?.pending == true)
  }

  private func refresh(_ items: [ResourceRanking.Item]) {
    order = historical ? nil : ResourceRankOrder(items, ranking: ranking, timestamp: frame.id)
  }

  private var header: some View {
    HStack(spacing: 0) {
      HStack(spacing: 7) {
        Text(PulseLocalization.string("Name"))
        if !historical, highlight != nil {
          Button(PulseLocalization.string("Resume sorting")) {
            highlight = nil
            refresh(ranking.items(in: frame))
          }
          .buttonStyle(.plain).foregroundStyle(PulseDesignTokens.accent)
          .accessibilityIdentifier("resourceResume")
        } else if !historical && hovering {
          Text(PulseLocalization.string("Order held"))
            .font(.system(size: 10)).foregroundStyle(PulseDesignTokens.accent)
            .help(PulseLocalization.string("Move the pointer away to resume sorting."))
        }
      }
      .padding(.leading, 8)
      .frame(maxWidth: .infinity, alignment: .leading)
      ForEach(ResourceMetric.allCases, id: \.self) { metric in
        Button {
          highlight = nil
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
  let select: () -> Void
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
    .contentShape(Rectangle())
    .onTapGesture(perform: select)
    .onHover { hovered = $0 }
    .accessibilityAddTraits(highlighted ? .isSelected : [])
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

  private var unavailable: some View {
    Text(PulseLocalization.string("Not found")).foregroundStyle(PulseDesignTokens.muted)
      .font(.system(size: 10))
      .help(PulseLocalization.string("No matching instance. The task may have exited."))
  }

  @ViewBuilder private var operation: some View {
    if historical {
      if let current = controller.live(target.id), target.matchesLive(current) {
        Button(PulseLocalization.string("Locate")) { locate(target) }
          .controlSize(.small)
          .accessibilityLabel(PulseLocalization.format("Locate %@ in Live", item.name))
      } else {
        unavailable
      }
    } else if !item.available {
      unavailable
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
