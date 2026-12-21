import Combine
import Foundation

enum ToolboxTool: String, CaseIterable, Hashable, Identifiable {
  case videoToGif

  var id: String { rawValue }

  var title: String {
    switch self {
    case .videoToGif:
      PulseLocalization.string("Video to GIF")
    }
  }

  var subtitle: String {
    switch self {
    case .videoToGif:
      PulseLocalization.string("Drop a video to create a sharp, compact GIF.")
    }
  }

  var symbol: String {
    switch self {
    case .videoToGif:
      "film"
    }
  }
}

@MainActor
final class ToolboxPresentation: ObservableObject {
  static let pinnedKey = "toolboxPinnedOnTop"

  @Published var selectedTool: ToolboxTool
  @Published var isPinnedOnTop: Bool {
    didSet {
      defaults.set(isPinnedOnTop, forKey: Self.pinnedKey)
    }
  }

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard, selectedTool: ToolboxTool = .videoToGif) {
    self.defaults = defaults
    self.selectedTool = selectedTool
    if defaults.object(forKey: Self.pinnedKey) == nil {
      self.isPinnedOnTop = true
    } else {
      self.isPinnedOnTop = defaults.bool(forKey: Self.pinnedKey)
    }
  }

  func open(_ tool: ToolboxTool? = nil) {
    if let tool { selectedTool = tool }
  }
}
