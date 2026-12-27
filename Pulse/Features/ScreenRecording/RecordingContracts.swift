import Combine
import Foundation
import ScreenCaptureKit

enum RecordingMode: String, CaseIterable, Sendable {
  case display, window, region
}

/// The filter is the user's authorization for this selection only. A vanished
/// source must never be replaced with a less restrictive display filter.
@MainActor
struct RecordingSource {
  let filter: SCContentFilter
  let mode: RecordingMode
  let pixelSize: CGSize
  let sourceRect: CGRect?
  let name: String
  let isValid: @MainActor () -> Bool
}

@MainActor
protocol RecordingPicking: AnyObject {
  func pick(_ mode: RecordingMode) async throws -> RecordingSource?
  func cancel()
}

@MainActor
protocol RecordingEngine: AnyObject {
  /// Returns after the first frame has been accepted. Each engine owns one stream.
  func start(
    source: RecordingSource, output: URL, audioEnabled: Bool,
    onInterruption: @escaping @MainActor @Sendable (String?) -> Void
  ) async throws
  func setAudioEnabled(_ enabled: Bool)
  /// Finishes and verifies the temporary movie before the caller publishes it.
  func stop() async throws
}

enum RecordingPhase: Equatable, Sendable {
  case idle, choosing, picking, preparing, recording, saving, saved, failed
}

/// Only presentation state crosses into the toolbar. No frame callbacks or
/// per-second changes invalidate the Home view.
@MainActor
final class RecordingPanelModel: ObservableObject {
  @Published var phase: RecordingPhase = .idle
  @Published var mode: RecordingMode?
  @Published var sourceName: String?
  @Published var audioEnabled = true
  @Published var directory: URL
  @Published var startedAt: Date?
  @Published var stopShortcut: String?
  @Published var resultURL: URL?
  @Published var message: String?

  var pick: (RecordingMode) -> Void = { _ in }
  var toggleAudio: () -> Void = {}
  var chooseDirectory: () -> Void = {}
  var start: () -> Void = {}
  var stop: () -> Void = {}
  var reveal: () -> Void = {}
  var cancel: () -> Void = {}
  var retry: () -> Void = {}

  init(directory: URL) {
    self.directory = directory
  }
}
