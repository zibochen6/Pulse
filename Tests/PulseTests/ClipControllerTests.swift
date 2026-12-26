import AppKit
import Combine
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class ClipControllerTests: XCTestCase {
  func testStageTracksRetriesAndOlderSnapshots() throws {
    var state = ClipSnapshot(phase: .running, activity: "transcribing")
    let legacy = try JSONDecoder().decode(ClipSnapshot.self, from: JSONEncoder().encode(state))
    XCTAssertNil(legacy.recent)
    XCTAssertEqual(legacy.stage, 2)
    state.recent = [ClipActivity(at: 1, activity: "drafting.douyin")]
    XCTAssertEqual(state.stage, 5)
    state.recent?.append(ClipActivity(at: 2, activity: "covers"))
    XCTAssertEqual(state.stage, 4)
    state.phase = .failed
    XCTAssertEqual(state.stage, 4)
    state.phase = .completed
    XCTAssertEqual(state.stage, ClipSnapshot.stageCount)
    state.phase = .noClip
    XCTAssertNil(state.stage)
  }

  private func captureProgress(_ clips: ClipController) throws {
    for name in [NSAppearance.Name.aqua, .darkAqua] {
      let content = VStack(spacing: 0) {
        ClipResultLink(clips: clips, open: {})
        ClipDetailView(clips: clips, openSettings: {})
      }
      .frame(width: 400, height: 460)
      .padding(.vertical, 10)
      .background(PulseDesignTokens.background)
      let host = NSHostingView(rootView: content)
      host.appearance = NSAppearance(named: name)
      host.frame = NSRect(x: 0, y: 0, width: 400, height: 480)
      host.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
      let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
      attachment.name = "ClipProgress-" + name.rawValue
      attachment.lifetime = .keepAlways
      add(attachment)
    }
  }

  func testEmptyOrPreviouslyClearedDownloadsDoNotStartCodex() async throws {
    let data = try Fixture()
    defer { data.clean() }
    let clips = data.controller()
    try Data([1]).write(to: data.downloads.appendingPathComponent("work-demo.mp4"))
    clips.start()
    try await until { clips.snapshot.phase == .noClip }
    try Data([1]).write(to: data.downloads.appendingPathComponent("IMG_12.mov"))
    data.defaults.set(
      Date.now.addingTimeInterval(2).timeIntervalSince1970, forKey: "clipIgnoreAddedThrough")
    clips.start()
    try await until { clips.snapshot.phase == .noClip }
    XCTAssertFalse(FileManager.default.fileExists(atPath: data.support.path))
    XCTAssertFalse(
      FileManager.default.fileExists(atPath: data.root.appendingPathComponent("invoked").path))
  }

  func testFinderSelectionUsesArrivalOrderAndIgnoresLookalikes() throws {
    let data = try Fixture()
    defer { data.clean() }
    for name in ["IMG_55.MOV", "rec_23.Mp4", "rec_24.mp4.part", "work-demo.mp4", "IMG_2.mp4"] {
      try Data([1]).write(to: data.downloads.appendingPathComponent(name))
    }
    let old = data.downloads.appendingPathComponent("IMG_55.MOV")
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast], ofItemAtPath: old.path)
    try FileManager.default.createSymbolicLink(
      at: data.downloads.appendingPathComponent("rec_99.MP4"),
      withDestinationURL: old)
    let selected = try XCTUnwrap(RecordingSelection.latest(in: data.downloads))
    XCTAssertEqual(selected.lastPathComponent, "rec_23.Mp4")
  }

  func testLiveEventsDedupSettingsSnapshotAndRecoveryAcrossViews() async throws {
    let data = try Fixture()
    defer { data.clean() }
    try Data([7]).write(to: data.downloads.appendingPathComponent("rec_101.mp4"))
    let clips = data.controller()
    clips.start()
    let id = clips.snapshot.id
    clips.start()
    clips.model = "next-model"
    clips.effort = "high"
    XCTAssertEqual(clips.snapshot.id, id)
    try await until {
      FileManager.default.fileExists(atPath: data.root.appendingPathComponent("invoked").path)
    }
    XCTAssertEqual(clips.snapshot.phase, .starting)
    try data.signal("begin")
    try await until { clips.snapshot.phase == .running && clips.snapshot.stage == 3 }
    XCTAssertEqual(clips.snapshot.activity, "preflight")
    XCTAssertEqual(clips.snapshot.recent?.map(\.activity),
      ["fingerprint", "launch", "turn", "ingesting", "preflight"])
    try captureProgress(clips)
    XCTAssertEqual(clips.snapshot.model, "gpt-6.2-sol")
    XCTAssertEqual(clips.snapshot.effort, "low")
    XCTAssertFalse(clips.canMarkResultDone)
    clips.markResultDone(id: id)
    let reopened = data.controller()
    reopened.restore()
    reopened.start()
    XCTAssertEqual(reopened.snapshot.id, id)
    XCTAssertEqual(reopened.snapshot.phase, .running)
    XCTAssertEqual(reopened.snapshot.recent, clips.snapshot.recent)
    XCTAssertEqual(reopened.model, "next-model")
    try data.signal("finish")
    try await until { clips.snapshot.phase == .attention && reopened.snapshot.phase == .attention }
    XCTAssertEqual(clips.snapshot.stage, 3, "A blocked result must not advance to drafts")
    XCTAssertEqual(clips.snapshot.recent?.last?.activity, "checkingResult")
    XCTAssertTrue(clips.canMarkResultDone)
    XCTAssertFalse(clips.isResultDone)
    XCTAssertEqual(clips.snapshot.platforms.count, 4)
    XCTAssertEqual(clips.snapshot.platforms.first?.status, "needs_login")
    XCTAssertEqual(clips.snapshot.platforms.last?.status, "page_only")
    XCTAssertNotNil(clips.snapshot.folderURL)
    XCTAssertNotNil(clips.snapshot.reviewURL)
    let invocations = try String(
      contentsOf: data.root.appendingPathComponent("invoked"), encoding: .utf8)
    XCTAssertEqual(invocations.split(separator: "\n").count, 1)
    XCTAssertTrue(invocations.contains("--model gpt-6.2-sol"))
    XCTAssertTrue(invocations.contains(#"model_reasoning_effort="low""#))
  }

  func testCLIExitStopsActivityAndKeepsJobFiles() async throws {
    let data = try Fixture()
    defer { data.clean() }
    try Data([7]).write(to: data.downloads.appendingPathComponent("rec_101.mp4"))
    try data.signal("begin")
    try data.signal("abort")
    let clips = data.controller()
    clips.start()
    try await until { clips.snapshot.phase == .failed }
    XCTAssertNotNil(clips.snapshot.folderURL)
    XCTAssertFalse(clips.snapshot.phase.isActive)
    XCTAssertTrue(clips.snapshot.detail?.contains("19") == true)
  }

  func testStoppedWorkerPublishesFailureAndItsExplanationTogether() throws {
    let data = try Fixture()
    defer { data.clean() }
    try FileManager.default.createDirectory(at: data.support, withIntermediateDirectories: true)
    let running = ClipSnapshot(phase: .running, source: "rec_101.mp4")
    try JSONEncoder().encode(running).write(to: data.support.appendingPathComponent("latest.json"))

    let clips = data.controller()
    var failures: [ClipSnapshot] = []
    let changes = clips.$snapshot.sink {
      if $0.phase == .failed { failures.append($0) }
    }
    clips.restore()

    withExtendedLifetime(changes) {
      XCTAssertEqual(failures, [clips.snapshot])
      XCTAssertFalse(failures.first?.detail?.isEmpty ?? true)
    }
  }

  func testDoneHidesOnlyTheSelectedResultAndSurvivesRestart() throws {
    let data = try Fixture()
    defer { data.clean() }
    try FileManager.default.createDirectory(at: data.support, withIntermediateDirectories: true)
    let review = data.root.appendingPathComponent("review.html")
    try Data("Review".utf8).write(to: review)
    let latest = data.support.appendingPathComponent("latest.json")
    let result = ClipSnapshot(
      phase: .attention, source: "rec_101.mp4", folder: data.root.path, review: review.path)
    let original = try JSONEncoder().encode(result)
    try original.write(to: latest)

    let clips = data.controller()
    clips.restore()
    XCTAssertTrue(clips.canMarkResultDone)
    clips.markResultDone(id: "old-result")
    XCTAssertFalse(clips.isResultDone)
    clips.markResultDone(id: result.id)
    XCTAssertTrue(clips.isResultDone)
    XCTAssertEqual(try Data(contentsOf: latest), original)

    let reopened = data.controller()
    reopened.restore()
    XCTAssertTrue(reopened.isResultDone)
    XCTAssertEqual(reopened.snapshot, result)
    XCTAssertEqual(reopened.previousResult, result)
    XCTAssertEqual(reopened.snapshot.reviewURL, review.resolvingSymlinksInPath())

    // A different run of the same recording gets its own Home status.
    let next = ClipSnapshot(phase: .completed, source: result.source)
    try JSONEncoder().encode(next).write(to: latest)
    reopened.restore()
    XCTAssertEqual(reopened.snapshot.id, next.id)
    XCTAssertTrue(reopened.canMarkResultDone)
    reopened.markResultDone(id: result.id)
    XCTAssertFalse(reopened.isResultDone)
    reopened.markResultDone(id: next.id)
    XCTAssertTrue(reopened.isResultDone)
  }

  func testModelDetectionDelaysOnlyTheSpinnerAndRespectsReducedMotion() async throws {
    struct PausedCatalogReader: CodexModelCatalogReading {
      let gate: AsyncStream<Void>

      func readModelCatalog() async throws -> CodexModelCatalog {
        for await _ in gate {}
        throw CodexUsageError.binaryNotFound
      }
    }

    let data = try Fixture()
    defer { data.clean() }
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let clips = data.controller(modelCatalog: PausedCatalogReader(gate: gate.stream))
    let detection = Task { await clips.refreshCodexModels() }
    try await until { clips.catalogState == .detecting }

    func settings(reduced: Bool) -> some View {
      ClipSettingsView(clips: clips).environment(\.pulseReduceMotionOverride, reduced)
    }
    func showsSpinner(_ view: NSView) -> Bool {
      view is NSProgressIndicator || view.subviews.contains(where: showsSpinner)
    }

    let host = NSHostingView(rootView: settings(reduced: false))
    host.frame = NSRect(x: 0, y: 0, width: 502, height: 334)
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse(showsSpinner(host), "The first frame already says Detecting")
    try await until {
      host.layoutSubtreeIfNeeded()
      return showsSpinner(host)
    }
    host.rootView = settings(reduced: true)
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse(showsSpinner(host))
    XCTAssertEqual(clips.catalogState, .detecting)

    gate.continuation.finish()
    await detection.value
    host.rootView = settings(reduced: false)
    host.layoutSubtreeIfNeeded()
    XCTAssertFalse(showsSpinner(host))
    guard case .unavailable = clips.catalogState else { return XCTFail("Missing failure state") }
  }

  func testAutoDetectionSeedsUnsetDefaultsPreservesExplicitChoicesAndSyncsEfforts() async throws {
    let data = try Fixture()
    defer { data.clean() }
    let astra = CodexModelInfo(
      id: "gpt-6.3-astra",
      displayName: "GPT-6.3-Astra",
      description: "Flagship",
      isDefault: true,
      defaultReasoningEffort: "medium",
      supportedReasoningEfforts: [
        CodexReasoningOption(effort: "low", description: "Fast"),
        CodexReasoningOption(effort: "medium", description: "Balanced"),
        CodexReasoningOption(effort: "max", description: "Maximum"),
        CodexReasoningOption(effort: "persistent", description: "Keep working"),
      ])
    let luna = CodexModelInfo(
      id: "gpt-6-luna",
      displayName: "GPT-6-Luna",
      description: "Compact",
      isDefault: false,
      defaultReasoningEffort: "medium",
      supportedReasoningEfforts: [
        CodexReasoningOption(effort: "low", description: "Fast"),
        CodexReasoningOption(effort: "medium", description: "Balanced"),
      ])
    let catalog = CodexModelCatalog(
      binaryPath: "/usr/local/bin/codex",
      models: [astra, luna],
      configuredModel: "gpt-6.3-astra",
      configuredEffort: "max")

    let clips = data.controller(modelCatalog: StubCatalogReader(result: .success(catalog)))
    await clips.refreshCodexModelsIfNeeded()
    XCTAssertEqual(clips.catalogState, .loaded(catalog))
    XCTAssertEqual(clips.model, "gpt-6.3-astra")
    XCTAssertEqual(clips.effort, "max")

    clips.selectModel("gpt-6.3-astra")
    clips.effort = "persistent"
    XCTAssertEqual(clips.availableEfforts(for: "gpt-6.3-astra").map(\.effort).last, "persistent")

    // Switching to a model without `persistent` snaps effort to its supported default.
    clips.selectModel("gpt-6-luna")
    XCTAssertEqual(clips.model, "gpt-6-luna")
    XCTAssertEqual(clips.effort, "medium")

    // Reopening preserves explicit saved preferences instead of overwriting with Codex defaults.
    let reopened = data.controller(modelCatalog: StubCatalogReader(result: .success(catalog)))
    await reopened.refreshCodexModelsIfNeeded()
    XCTAssertEqual(reopened.model, "gpt-6-luna")
    XCTAssertEqual(reopened.effort, "medium")
  }

  func testStartSupportsDetectedPersistentEffortAndUnavailableCatalogLeavesSavedModelIntact()
    async throws
  {
    let data = try Fixture()
    defer { data.clean() }
    data.defaults.set("gpt-6.3-astra", forKey: "clipModel")
    data.defaults.set("persistent", forKey: "clipEffort")
    try Data([7]).write(to: data.downloads.appendingPathComponent("rec_101.mp4"))
    try data.signal("begin")
    try data.signal("finish")

    let clips = data.controller(
      modelCatalog: StubCatalogReader(result: .failure(CodexUsageError.binaryNotFound)))
    await clips.refreshCodexModelsIfNeeded()
    if case .unavailable(let message) = clips.catalogState {
      XCTAssertFalse(message.isEmpty)
    } else {
      XCTFail("Expected unavailable state")
    }
    XCTAssertEqual(clips.model, "gpt-6.3-astra")
    XCTAssertEqual(clips.effort, "persistent")

    clips.start()
    try await until { clips.snapshot.phase == .attention }
    let invocations = try String(
      contentsOf: data.root.appendingPathComponent("invoked"), encoding: .utf8)
    XCTAssertTrue(invocations.contains("--model gpt-6.3-astra"))
    XCTAssertTrue(invocations.contains(#"model_reasoning_effort="persistent""#))

    let inactive = ClipController.production(defaults: data.defaults, live: false)
    await inactive.refreshCodexModelsIfNeeded()
    XCTAssertEqual(inactive.catalogState, .idle)
  }

  private func until(_ predicate: @MainActor () -> Bool) async throws {
    let limit = Date.now.addingTimeInterval(10)
    while !predicate(), Date.now < limit { try await Task.sleep(for: .milliseconds(30)) }
    guard predicate() else { throw NSError(domain: "Timed out waiting for clip fixture", code: 1) }
  }

  private struct StubCatalogReader: CodexModelCatalogReading {
    let result: Result<CodexModelCatalog, Error>

    func readModelCatalog() async throws -> CodexModelCatalog {
      try result.get()
    }
  }

  @MainActor private final class Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Pulse clip \(UUID())")
    let suite = "Pulse.ClipTests.\(UUID())"
    var defaults: UserDefaults { UserDefaults(suiteName: suite)! }
    var downloads: URL { root.appendingPathComponent("Downloads") }
    var support: URL { root.appendingPathComponent("Support") }

    init() throws {
      let skill = root.appendingPathComponent(ClipController.skill)
      for url in [skill.deletingLastPathComponent(), downloads] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      }
      try Data().write(to: skill)
      defaults.set(root.path, forKey: "clipWorkspace")
      let fake = root.appendingPathComponent("synthetic-codex")
      try Self.script.write(to: fake, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fake.path)
    }

    func controller(modelCatalog: (any CodexModelCatalogReading)? = nil) -> ClipController {
      let fake = root.appendingPathComponent("synthetic-codex").path
      return ClipController(
        defaults: defaults, support: support, downloads: downloads, live: true,
        tools: { (URL(fileURLWithPath: "/usr/bin/python3"), fake) },
        modelCatalog: modelCatalog)
    }

    func signal(_ name: String) throws { try Data().write(to: root.appendingPathComponent(name)) }

    func clean() {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: root)
    }

    static let script = #"""
      #!/bin/sh
      cat >/dev/null
      echo "$*" >> invoked
      while [ "$1" != "--output-last-message" ]; do shift; done
      result="$2"
      while [ ! -f begin ]; do sleep 0.03; done
      echo '{"type":"turn.started"}'
      if [ -f abort ]; then exit 19; fi
      echo '{"type":"item.started","item":{"type":"command_execution","command":"python workflow.py ingest --source demo"}}'
      echo '{"type":"item.started","item":{"type":"command_execution","command":"python workflow.py preflight --plan demo"}}'
      echo '{"type":"item.started","item":{"type":"command_execution","command":"ls"}}'
      while [ ! -f finish ]; do sleep 0.03; done
      mkdir -p output/rec_101/publish
      echo review > output/rec_101/publish/review.html
      echo '{"outcome":"blocked","message":"Fixture","review":"publish/review.html","platforms":{"douyin":{"status":"needs_login"},"bilibili":{"status":"page_only"}}}' > "$result"
      echo '{"type":"turn.completed"}'
      """#
  }
}
