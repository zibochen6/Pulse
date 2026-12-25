import SwiftUI

enum ResourceMetric: String, CaseIterable {
  case cpu = "CPU"
  case memory = "Memory"
  case disk = "Disk"
  case network = "Network"

  var symbol: String {
    switch self {
    case .cpu: "cpu"
    case .memory: "memorychip"
    case .disk: "internaldrive"
    case .network: "arrow.up.arrow.down"
    }
  }

  func value(_ usage: ResourceUsage) -> Double? {
    switch self {
    case .cpu: usage.cpu
    case .memory: usage.memory
    case .disk: total(usage.read, usage.written)
    case .network: total(usage.download, usage.upload)
    }
  }

  private func total(_ a: Double?, _ b: Double?) -> Double? {
    guard let a, let b else { return nil }
    return a + b
  }

  var note: String {
    switch self {
    case .cpu: "100% = one core per process. A dash means unavailable."
    case .memory: "Memory pressure"
    case .disk: "Disk totals include readable processes only. ↓ Read  ↑ Write"
    case .network: "Physical interfaces. Proxies may relay other apps’ traffic. ↓ In  ↑ Out"
    }
  }
}

enum ResourceFormat {
  static let capacity = Double(ProcessInfo.processInfo.physicalMemory)
  static func percent(_ value: Double?) -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: value < 10 && value != 0 ? "%.1f%%" : "%.0f%%", value)
  }

  static func bytes(_ value: Double?, rate: Bool = false) -> String {
    guard var value, value.isFinite, value >= 0 else { return "—" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var index = 0
    while value >= 1024 && index < units.count - 1 {
      value /= 1024
      index += 1
    }
    let number = String(
      format: value < 100 && index > 0 && value != value.rounded() ? "%.1f" : "%.0f", value)
    return "\(number) \(units[index])" + (rate ? "/s" : "")
  }

  static func time(_ date: Date) -> String {
    date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits))
  }
}

private struct PressureBadge: View {
  let pressure: ResourcePressure?

  var body: some View {
    let (label, tint) = status
    HStack(spacing: 4) {
      Circle().fill(tint).frame(width: 6, height: 6)
      Text(PulseLocalization.string("Pressure"))
      Text(PulseLocalization.string(label)).foregroundStyle(tint).fontWeight(.semibold)
    }
    .lineLimit(1)
  }

  private var status: (String, Color) {
    switch pressure {
    case .normal: ("Normal", PulseDesignTokens.success)
    case .warning: ("Elevated", PulseDesignTokens.warning)
    case .critical: ("Critical", PulseDesignTokens.destructive)
    case nil: ("Unknown", PulseDesignTokens.muted)
    }
  }
}

struct ResourceSummaryView: View {
  @ObservedObject var controller: ResourceController
  let open: () -> Void

  @State private var hovered = false

  var body: some View {
    let frame = controller.latest
    Button(action: open) {
      HStack(spacing: 0) {
        reading("cpu", "CPU", ResourceFormat.percent(frame?.usage.cpu))
          .frame(width: 101, alignment: .leading)
        reading("memorychip", "RAM", Self.memoryText(frame?.usage.memory))
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(.trailing, 9)
        PressureBadge(pressure: frame?.pressure)
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(PulseDesignTokens.muted)
        Image(systemName: "chevron.right")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(hovered ? PulseDesignTokens.accent : PulseDesignTokens.muted)
          .padding(.leading, 8)
      }
      .lineLimit(1).minimumScaleFactor(0.84)
      .padding(.horizontal, 6)
      .frame(height: 18)
      .contentShape(Rectangle())
    }
    .buttonStyle(PulseRowButtonStyle(isHovered: hovered))
    .onHover { hovered = $0 }
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["resourceSummary": $0]
    }
    .padding(.horizontal, PulseDesignTokens.contentInset)
    .padding(.bottom, 6)
    .help(PulseLocalization.string("Open Resource Monitor"))
    .accessibilityIdentifier("resourceSummary")
  }

  private func reading(_ symbol: String, _ label: String, _ value: String) -> some View {
    HStack(spacing: 5) {
      Image(systemName: symbol).font(.system(size: 12))
        .frame(width: 15).accessibilityHidden(true)
      Text(PulseLocalization.string(label))
      Text(verbatim: value)
        .fontWeight(.semibold).monospacedDigit()
        .foregroundStyle(PulseDesignTokens.ink)
    }
    .font(.system(size: PulseDesignTokens.caption, weight: .medium))
    .foregroundStyle(PulseDesignTokens.muted)
  }

  static func memoryText(_ bytes: Double?, capacity: Double = ResourceFormat.capacity) -> String {
    let used = ResourceFormat.bytes(bytes)
    let total = ResourceFormat.bytes(capacity)
    // Share the unit only when both readings use it.
    let unit = total.split(separator: " ").last.map { " " + $0 } ?? ""
    let amount = used.hasSuffix(unit) ? String(used.dropLast(unit.count)) : used
    return amount + " / " + total
  }
}

struct ResourceMetricCard: View {
  let metric: ResourceMetric
  let frame: ResourceFrame?
  let selected: Bool
  let choose: () -> Void

  var body: some View {
    Button(action: choose) {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 5) {
          Image(systemName: metric.symbol)
          Text(PulseLocalization.string(metric.rawValue))
          Spacer(minLength: 0)
          if selected {
            Image(systemName: "chart.xyaxis.line").font(.system(size: 10, weight: .bold))
          }
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(selected ? PulseDesignTokens.accent : PulseDesignTokens.muted)
        values
          .frame(maxWidth: .infinity, minHeight: 35, alignment: .leading)
          .monospacedDigit()
      }
      .lineLimit(1)
      .minimumScaleFactor(0.8)
      .padding(.horizontal, 10).frame(height: 69)
    }
    .buttonStyle(
      PulseProviderStatusStyle(
        paper: selected ? PulseDesignTokens.mintPaper : PulseDesignTokens.taskCardSurface)
    )
    .overlay {
      if selected {
        RoundedRectangle(cornerRadius: PulseDesignTokens.cornerMedium)
          .strokeBorder(PulseDesignTokens.accent.opacity(0.65), lineWidth: 1)
          .allowsHitTesting(false)
      }
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("resourceMetric.\(metric.rawValue)")
    .help(PulseLocalization.string(metric.note))
  }

  @ViewBuilder private var values: some View {
    let usage = frame?.usage
    switch metric {
    case .cpu:
      Text(verbatim: ResourceFormat.percent(usage?.cpu))
        .font(.system(size: 25, weight: .semibold, design: .rounded))
    case .memory:
      VStack(alignment: .leading, spacing: 1) {
        Text(verbatim: ResourceFormat.bytes(usage?.memory))
          .font(.system(size: 16, weight: .semibold, design: .rounded))
        PressureBadge(pressure: frame?.pressure).font(.system(size: 10.5))
      }
    case .disk, .network:
      VStack(alignment: .leading, spacing: 1) {
        Text(
          verbatim: "↓ "
            + ResourceFormat.bytes(metric == .disk ? usage?.read : usage?.download, rate: true))
        Text(
          verbatim: "↑ "
            + ResourceFormat.bytes(metric == .disk ? usage?.written : usage?.upload, rate: true))
      }
      .font(.system(size: 12, weight: .semibold))
    }
  }
}

/// Store only coordinates in the drawing closure, never the process snapshots.
struct ResourceTimelineView: View {
  struct Point {
    let id: UInt64
    let date: Date
    let value: Double?
    let gap: Bool
  }

  let points: [Point]
  let metric: ResourceMetric
  @Binding var selection: UInt64?

  private var selectedIndex: Int? {
    if let selection { return points.firstIndex { $0.id == selection } }
    return points.indices.last
  }

  private var span: Double {
    guard let first = points.first, let last = points.last else { return 1 }
    return max(1, Double(last.id - first.id))
  }

  private func fraction(_ point: Point) -> Double {
    guard let first = points.first else { return 0 }
    return Double(point.id - first.id) / span
  }

  var body: some View {
    HStack(spacing: 10) {
      VStack(spacing: 0) {
        Text(
          selection == nil ? PulseLocalization.string("Live") : PulseLocalization.string("History")
        )
        .foregroundStyle(PulseDesignTokens.muted)
        Text(verbatim: selectedIndex.map { ResourceFormat.time(points[$0].date) } ?? "—")
          .font(.system(size: 13, weight: .semibold)).monospacedDigit()
        HStack(spacing: 5) {
          stepButton(-1, "chevron.left", "Previous sample")
          stepButton(1, "chevron.right", "Next sample")
        }
      }
      .frame(width: 79)
      VStack(spacing: 2) {
        Canvas { context, size in draw(&context, size: size) }
          .overlay {
            ResourceScrubber { x, width in
              selection = nearestSample(at: x, width: width)
            }
          }
          .help(PulseLocalization.string("Select a point to see the ranking at that time."))
          .accessibilityLabel(PulseLocalization.string(metric.rawValue))
          .accessibilityIdentifier("resourceTimeline")
        HStack {
          Text(verbatim: points.first.map { ResourceFormat.time($0.date) } ?? "—")
          Spacer()
          if points.dropFirst().contains(where: \.gap) {
            Text(PulseLocalization.string("Sampling gap"))
            Spacer()
          }
          Text(verbatim: points.last.map { ResourceFormat.time($0.date) } ?? "—")
        }.monospacedDigit().foregroundStyle(PulseDesignTokens.muted)
      }
    }
    .font(.system(size: 11, weight: .medium))
    .frame(height: 60)
  }

  func nearestSample(at x: CGFloat, width: CGFloat) -> UInt64? {
    let position = (x - 4) / max(1, width - 8)
    return points.min { abs(fraction($0) - position) < abs(fraction($1) - position) }?.id
  }

  private func stepButton(_ delta: Int, _ symbol: String, _ key: String) -> some View {
    let next = (selectedIndex ?? -2) + delta
    return Button {
      if points.indices.contains(next) { selection = points[next].id }
    } label: {
      Image(systemName: symbol)
    }
    .buttonStyle(PulseIconButtonStyle())
    .disabled(!points.indices.contains(next))
    .accessibilityLabel(PulseLocalization.string(key))
    .help(PulseLocalization.string(key))
  }

  private func draw(_ context: inout GraphicsContext, size: CGSize) {
    let peak: Double
    switch metric {
    case .cpu: peak = 100
    case .memory: peak = ResourceFormat.capacity
    case .disk, .network: peak = max(1, points.compactMap(\.value).max() ?? 0)
    }
    let height = max(1, size.height - 8)
    for y in [4.0, height * 0.5 + 4, height + 4] {
      let rect = CGRect(x: 0, y: y, width: size.width, height: 0.75)
      context.fill(Path(rect), with: .color(PulseDesignTokens.border))
    }
    let color = PulseDesignTokens.accent
    var line = Path()
    var previous: CGPoint?
    var area = Path()
    let bottom = height + 4
    let activeIndex = selectedIndex
    for (i, point) in points.enumerated() {
      let x = 4 + fraction(point) * max(0, size.width - 8)
      if i == activeIndex {
        context.fill(Path(CGRect(x: x, y: 0, width: 1, height: size.height)), with: .color(color))
      }
      guard let value = point.value else {
        previous = nil
        continue
      }
      let position = CGPoint(x: x, y: bottom - height * min(1, max(0, value / peak)))
      if let previous, !point.gap {
        line.addLine(to: position)
        area.move(to: CGPoint(x: previous.x, y: bottom))
        area.addLine(to: previous)
        area.addLine(to: position)
        area.addLine(to: CGPoint(x: x, y: bottom))
        area.closeSubpath()
      } else {
        line.move(to: position)
      }
      previous = position
      if i == activeIndex {
        context.fill(
          Path(ellipseIn: CGRect(x: x - 3.5, y: position.y - 3.5, width: 7, height: 7)),
          with: .color(color))
      }
    }
    context.fill(
      area,
      with: .linearGradient(
        Gradient(colors: [color.opacity(0.28), color.opacity(0.04)]),
        startPoint: .zero, endPoint: CGPoint(x: 0, y: bottom)))
    context.stroke(
      line, with: .color(color),
      style: StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))
  }
}

/// Capture the first click even when the pinned toolbox isn't the key window.
private struct ResourceScrubber: NSViewRepresentable {
  let select: (CGFloat, CGFloat) -> Void

  func makeNSView(context: Context) -> Surface { Surface() }

  func updateNSView(_ view: Surface, context: Context) {
    view.select = select
  }

  final class Surface: NSView {
    var select: ((CGFloat, CGFloat) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
    override func mouseUp(with event: NSEvent) { pick(event) }

    private func pick(_ event: NSEvent) {
      select?(convert(event.locationInWindow, from: nil).x, bounds.width)
    }
  }
}
