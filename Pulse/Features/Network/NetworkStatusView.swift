import SwiftUI

struct NetworkPresentation {
  let snapshot: NetworkSnapshot?
  let locale: Locale
  var refreshing = false
  private var exit: NetworkExit? { snapshot?.exit }
  var flag: String? {
    guard let region = snapshot?.region else { return nil }
    return region.unicodeScalars.compactMap { UnicodeScalar($0.value + 127397) }
      .map(String.init).joined()
  }

  var title: String {
    guard let snapshot else { return PulseLocalization.string("Checking network…") }
    if let region = snapshot.region {
      return locale.localizedString(forRegionCode: region) ?? region
    }
    if snapshot.route == .unavailable { return PulseLocalization.string("Route unavailable") }
    if snapshot.samples.contains(where: { $0.milliseconds != nil }) {
      return PulseLocalization.string("Unknown region")
    }
    if case .proxy = snapshot.route { return PulseLocalization.string("Proxy error") }
    return PulseLocalization.string("Network unavailable")
  }

  var latency: String? {
    if let value = snapshot?.median { return "\(value) ms" }
    return snapshot?.region == nil ? nil : (refreshing ? "…" : "— ms")
  }

  enum Quality { case fast, average, slow, unknown }
  var quality: Quality {
    guard let value = snapshot?.median else { return .unknown }
    return value < 500 ? .fast : (value <= 1500 ? .average : .slow)
  }

  var details: String {
    guard let snapshot else { return title }
    var rows = [title]
    if let exit { rows.append(PulseLocalization.format("Public IP   %@", exit.address)) }
    if let tunnel = snapshot.tunnel {
      rows.append("Clash TUN   " + tunnel.provider + " · " + tunnel.node)
      rows.append(PulseLocalization.format("Stable nodes   %lld/%lld", tunnel.ready, tunnel.total))
      rows.append(PulseLocalization.format("Switches today   %lld", tunnel.switches))
      if let since = snapshot.tunnelSince {
        rows.append(
          PulseLocalization.format(
            "Selected since   %@", since.formatted(date: .abbreviated, time: .shortened)))
      }
      switch tunnel.state {
      case "failed": rows.append(PulseLocalization.string("No healthy replacement confirmed"))
      case "checking": rows.append(PulseLocalization.string("Rechecking this route"))
      case "empty": rows.append(PulseLocalization.string("No eligible subscriptions"))
      default: break
      }
    } else {
      switch snapshot.route {
      case .unavailable:
        rows.append(PulseLocalization.string("Could not verify a single system route."))
      case .direct: rows.append(PulseLocalization.string("No system proxy"))
      case .proxy(_, let address):
        rows.append(PulseLocalization.format("System proxy   %@", address))
      }
    }
    if !snapshot.samples.isEmpty {
      let source = snapshot.sharedLine == nil ? "Measured by Pulse" : "Recent Longmao Guard samples"
      rows.append(PulseLocalization.string(snapshot.tunnel == nil ? source : "Recent TUN checks"))
    }
    if let info = snapshot.monitor {
      rows.append(PulseLocalization.string(info.mode) + " · " + info.line)
      rows.append(PulseLocalization.string(info.message))
      rows.append(PulseLocalization.string("Right-click for network controls"))
    }
    if refreshing {
      rows.append(PulseLocalization.string("Checking network…"))
    }
    if !snapshot.samples.isEmpty {
      rows.append("")
      for sample in snapshot.samples {
        let value =
          sample.milliseconds.map { "\($0) ms" }
          ?? PulseLocalization.string(sample.timedOut ? "Timed out" : "Unavailable")
        let time =
          sample.sampledAt.map { "    " + $0.formatted(date: .omitted, time: .standard) } ?? ""
        rows.append("\(sample.site.rawValue)    \(value)\(time)")
      }
      rows.append("")
      rows.append(
        snapshot.median.map { PulseLocalization.format("Median TTFB   %lld ms", $0) }
          ?? PulseLocalization.string("Fewer than three valid responses"))
    }
    let time = snapshot.date.formatted(date: .omitted, time: .standard)
    rows.append(PulseLocalization.format("Updated at %@", time))
    rows.append(PulseLocalization.string("Click to check again"))
    return rows.joined(separator: "\n")
  }

  var color: Color {
    switch quality {
    case .fast: PulseDesignTokens.success
    case .average: PulseDesignTokens.warning
    case .slow: PulseDesignTokens.destructive
    case .unknown: PulseDesignTokens.muted
    }
  }
}

struct NetworkStatusView: View {
  @ObservedObject var controller: NetworkStatusController
  @Environment(\.locale) private var locale
  @State private var hovered = false

  var body: some View {
    let model = NetworkPresentation(
      snapshot: controller.snapshot, locale: locale, refreshing: controller.isRefreshing)
    Button {
      if controller.pausedUntil != nil { controller.togglePause() } else { controller.refresh() }
    } label: {
      HStack(spacing: 6) {
        PulseBusyGlyph(isBusy: controller.isRefreshing && model.flag == nil) {
          if controller.pausedUntil != nil {
            Image(systemName: "pause.circle")
          } else if let flag = model.flag {
            Text(verbatim: flag).font(.system(size: 17))
          } else {
            Image(systemName: controller.snapshot == nil ? "globe" : "exclamationmark.triangle")
              .foregroundStyle(
                controller.snapshot == nil ? PulseDesignTokens.muted : PulseDesignTokens.warning)
          }
        }
        .frame(width: 21, height: 20)
        Group {
          if let code = controller.snapshot?.region {
            ViewThatFits(in: .horizontal) {
              Text(verbatim: model.title).fixedSize()
              Text(verbatim: code)
            }
          } else {
            Text(verbatim: model.title)
          }
        }
        .font(.system(size: PulseDesignTokens.label, weight: .semibold))
        if let latency = model.latency {
          if controller.isRefreshing {
            PulseBusyGlyph(isBusy: true) { Circle().fill(model.color).frame(width: 6, height: 6) }
              .frame(width: 12, height: 14)
          } else {
            Circle().fill(model.color).frame(width: 6, height: 6)
          }
          Text(verbatim: latency)
            .font(.system(size: PulseDesignTokens.footnote, weight: .medium).monospacedDigit())
            .foregroundStyle(PulseDesignTokens.muted)
            .fixedSize()
        }
      }
      .lineLimit(1)
      .padding(.horizontal, 4)
      .frame(height: 22)
      .contentShape(Rectangle())
    }
    .buttonStyle(PulseRowButtonStyle(isHovered: hovered))
    .onHover { hovered = $0 }
    .contextMenu {
      if controller.managed {
        if let info = controller.snapshot?.monitor {
          Text(verbatim: PulseLocalization.string(info.mode) + " · " + info.line)
          Text(verbatim: PulseLocalization.string(info.message))
          Menu("Site checks") {
            ForEach(controller.snapshot?.samples ?? [], id: \.site) { sample in
              let value =
                sample.milliseconds.map { "\($0) ms" } ?? PulseLocalization.string("Unavailable")
              Text(verbatim: sample.site.rawValue + "    " + value)
            }
          }
          if !info.history.isEmpty {
            Menu("Last 7 days") {
              Text("Route · success · mean TTFB")
              ForEach(info.history.indices, id: \.self) { index in
                Text(verbatim: info.history[index])
              }
            }
          }
          Divider()
        }
        if let until = controller.pausedUntil {
          Text(
            verbatim: PulseLocalization.format(
              "Paused until %@", until.formatted(date: .omitted, time: .shortened)))
          Button("Resume monitoring") { controller.togglePause() }
        } else {
          Button("Check now") { controller.refresh() }
          Button("Pause for 30 minutes") { controller.togglePause() }
        }
        Button {
          controller.toggleNotifications()
        } label: {
          if controller.noticesEnabled {
            Text("Disable network notifications")
          } else {
            Text("Enable network notifications…")
          }
        }
      }
    }
    .help(
      Text(
        verbatim: controller.pausedUntil.map {
          PulseLocalization.format(
            "Paused until %@", $0.formatted(date: .omitted, time: .shortened))
            + "\n" + PulseLocalization.string("Right-click for network controls")
        } ?? model.details)
    )
    .accessibilityLabel(
      Text(verbatim: [model.title, model.latency].compactMap { $0 }.joined(separator: ", "))
    )
    .accessibilityHint(Text("Click to check again"))
    .accessibilityIdentifier("networkStatusButton")
    .anchorPreference(key: ProviderHeaderBoundsKey.self, value: .bounds) {
      ["networkStatusButton": $0]
    }
  }
}
