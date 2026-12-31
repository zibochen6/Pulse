import AppKit
import Foundation

enum MenuBarProvider: String, CaseIterable, Identifiable, Sendable {
  case codex
  case antigravity

  var id: String { rawValue }

  var providerID: ProviderID {
    switch self {
    case .codex: .codex
    case .antigravity: .antigravity
    }
  }

  var displayName: String {
    switch self {
    case .codex: "Codex"
    case .antigravity: PulseLocalization.string("Gemini · Antigravity")
    }
  }

  var iconResourceName: String {
    switch self {
    case .codex: "CodexMenuIcon"
    case .antigravity: "AntigravityMenuIcon"
    }
  }
}

struct MenuBarStatusPresentation: Equatable, Sendable {
  let provider: MenuBarProvider
  let title: String
  let toolTip: String
}

enum MenuBarStatusFormatter {
  static func resolve(
    provider: MenuBarProvider,
    showName: Bool,
    state: UsageRefreshState,
    isEnabled: Bool,
    hasImage: Bool = true
  ) -> MenuBarStatusPresentation {
    let value =
      isEnabled
      ? quotaTitle(for: provider, state: state)
      : "--"
    let name = showName || !hasImage ? "Pulse " : ""
    let title = " \(name)\(value)"
    let toolTip = toolTip(for: provider, state: state, isEnabled: isEnabled)
    return MenuBarStatusPresentation(provider: provider, title: title, toolTip: toolTip)
  }

  private static func quotaTitle(for provider: MenuBarProvider, state: UsageRefreshState) -> String
  {
    switch provider {
    case .codex:
      UsageMenuFormatter.title(for: state)
    case .antigravity:
      AntigravityStatusSummary.title(for: state)
    }
  }

  private static func toolTip(
    for provider: MenuBarProvider, state: UsageRefreshState, isEnabled: Bool
  ) -> String {
    let name = provider.providerID.name
    guard isEnabled else {
      return PulseLocalization.format("%@ tracking is turned off", name)
    }
    switch state {
    case .loading:
      return PulseLocalization.format("%@ usage is loading", name)
    case .success(let snapshot):
      return PulseLocalization.format(
        "%@ usage · updated %@",
        name,
        DateFormatter.localizedString(
          from: snapshot.fetchedAt, dateStyle: .none, timeStyle: .short))
    case .unavailable(let message), .failure(let message):
      return message
    }
  }
}

@MainActor
enum MenuBarIconLoader {
  private static var cache: [MenuBarProvider: NSImage] = [:]

  static func image(for provider: MenuBarProvider) -> NSImage? {
    if let cached = cache[provider] {
      return cached
    }
    let loaded: NSImage?
    if let url = Bundle.main.url(forResource: provider.iconResourceName, withExtension: "png"),
      let bundledImage = NSImage(contentsOf: url)
    {
      loaded = bundledImage
    } else {
      loaded = NSImage(systemSymbolName: "waveform.path", accessibilityDescription: "Pulse")
    }
    guard let image = loaded else { return nil }
    image.size = NSSize(width: 18, height: 18)
    image.isTemplate = true
    cache[provider] = image
    return image
  }
}
