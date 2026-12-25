import Combine
import Foundation

enum ToolboxTool: String, CaseIterable, Hashable, Identifiable {
  case videoToGif, resources

  var id: String { rawValue }

  var title: String {
    switch self {
    case .videoToGif:
      PulseLocalization.string("Video to GIF")
    case .resources: PulseLocalization.string("Resource Monitor")
    }
  }

  var subtitle: String {
    switch self {
    case .videoToGif:
      PulseLocalization.string("Drop a video to create a sharp, compact GIF.")
    case .resources: PulseLocalization.string("Inspect current usage and the last five minutes.")
    }
  }

  var symbol: String {
    switch self {
    case .videoToGif:
      "film"
    case .resources: "waveform.path.ecg"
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
