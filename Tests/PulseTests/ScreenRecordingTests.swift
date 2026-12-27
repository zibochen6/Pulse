import ScreenCaptureKit
import XCTest

@testable import Pulse

@MainActor
final class ScreenRecordingTests: XCTestCase {
  private final class Choice: RecordingPicking {
    var valid = true
    var denied = false
    var delayed = false
    var substitute: RecordingMode?
    var pending: CheckedContinuation<RecordingSource?, Never>?

    func pick(_ mode: RecordingMode) async throws -> RecordingSource? {
      if denied { throw RecordingPickerError.permission }
      if delayed { return await withCheckedContinuation { pending = $0 } }
      return source(substitute ?? mode)
    }

    func source(_ mode: RecordingMode) -> RecordingSource {
      RecordingSource(
        filter: SCContentFilter(), mode: mode, pixelSize: CGSize(width: 320, height: 180),
        sourceRect: nil, name: mode.rawValue, isValid: { [weak self] in self?.valid == true })
    }

    // Deliberately allow a late selection to test the generation guard.
    func cancel() {}
  }

  private final class Engine: RecordingEngine {
    var starts: [RecordingMode] = []
    var stops = 0
    var audio: [Bool] = []
    var failedStart = false
    var failedStop = false
    var failAudioChange = false
    var waitForStart = false
    var waitForStop = false
    var firstFrame: CheckedContinuation<Void, Never>?
    var finish: CheckedContinuation<Void, Never>?
    var interrupt: (@MainActor @Sendable (String?) -> Void)?

    func start(
      source: RecordingSource, output: URL, audioEnabled: Bool,
      onInterruption: @escaping @MainActor @Sendable (String?) -> Void
    ) async throws {
      starts.append(source.mode)
      audio.append(audioEnabled)
      interrupt = onInterruption
      if failedStart { throw RecordingFailure.noFrame }
      if waitForStart { await withCheckedContinuation { firstFrame = $0 } }
      try Data([42]).write(to: output)
    }

    func setAudioEnabled(_ enabled: Bool) {
      if failAudioChange { interrupt?("clock lost") } else { audio.append(enabled) }
    }

    func stop() async throws {
      stops += 1
      if waitForStop { await withCheckedContinuation { finish = $0 } }
      if failedStop { throw RecordingFailure.write }
    }
  }

  @MainActor
  private struct Fixture {
    let domain = "PulseTests.recording." + UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(
      UUID().uuidString, isDirectory: true)
    let defaults: UserDefaults
    let choice = Choice()
    let engine = Engine()
    let controller: ScreenRecordingController
    var model: RecordingPanelModel { controller.model }

    init() throws {
      defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      defaults.set(root, forKey: RecordingDestination.preference)
      controller = ScreenRecordingController(defaults: defaults, picker: choice) { [engine] in
        engine
      }
    }

    func dispose() {
      defaults.removePersistentDomain(forName: domain)
      try? FileManager.default.removeItem(at: root)
    }

    func select(_ mode: RecordingMode = .window) async throws {
      controller.open()
      model.pick(mode)
      try await wait { model.phase == .choosing && model.sourceName != nil }
    }

    func wait(
      file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool
    ) async throws {
      for _ in 0..<600 {
        if condition() { return }
        try await Task.sleep(for: .milliseconds(5))
      }
      XCTFail("Unexpected recording phase \(model.phase)", file: file, line: line)
      throw CancellationError()
    }
  }

  func testExplicitSelectionAudioAndIdempotentStop() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.controller.open()
    f.model.start()
    XCTAssertTrue(f.model.audioEnabled)
    try await f.select(.region)
    XCTAssertTrue(f.engine.starts.isEmpty)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.root.path).isEmpty)
    f.model.toggleAudio()
    f.model.start()
    f.model.start()
    XCTAssertTrue(f.controller.isBusy)
    try await f.wait { f.model.phase == .recording }
    XCTAssertNotNil(f.model.startedAt)
    f.model.cancel()  // Hiding controls leaves the recording alive.
    f.controller.open()
    f.model.toggleAudio()
    f.model.toggleAudio()
    XCTAssertEqual(f.engine.audio, [false, true, false])
    f.model.stop()
    f.model.stop()
    f.engine.interrupt?("late event")
    try await f.wait { f.model.phase == .saved }
    XCTAssertEqual(f.engine.starts, [.region])
    XCTAssertEqual(f.engine.stops, 1)
    XCTAssertNil(f.model.message)
    XCTAssertNil(f.model.startedAt)
    XCTAssertFalse(f.controller.isBusy)
    var revealed: URL?
    f.controller.showInFinder = { revealed = $0 }
    f.model.reveal()
    let saved = try XCTUnwrap(revealed)
    XCTAssertEqual(try Data(contentsOf: saved), Data([42]))
    XCTAssertEqual(saved.pathExtension, "mp4")
    f.model.retry()
    XCTAssertTrue(f.model.audioEnabled)
    XCTAssertNil(f.model.sourceName)
    XCTAssertNil(f.model.resultURL)
    f.model.cancel()
    XCTAssertEqual(f.model.phase, .idle)
  }

  func testLateSelectionAndUnrelatedCallbackDoNotReplaceNewSource() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.choice.delayed = true
    f.controller.open()
    f.model.pick(.display)
    try await f.wait { f.choice.pending != nil }
    f.controller.open()
    XCTAssertEqual(f.model.phase, .choosing)
    f.choice.delayed = false
    try await f.select(.window)
    f.choice.pending?.resume(returning: f.choice.source(.display))
    await Task.yield()
    XCTAssertEqual(f.model.mode, .window)
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    let previous = f.engine.interrupt
    f.engine.interrupt?("window closed")
    try await f.wait { f.model.phase == .saved }
    XCTAssertEqual(f.model.message, "window closed")
    f.model.retry()
    try await f.select(.region)
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    previous?("stale callback")
    XCTAssertEqual(f.model.phase, .recording)
    f.controller.suspend()
    try await f.wait { f.model.phase == .saved }
    XCTAssertNotNil(f.model.message)
    XCTAssertEqual(f.engine.stops, 2)
  }

  func testDeniedInvalidAndMismatchedChoicesCannotWidenToDisplay() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.controller.open()
    f.choice.denied = true
    f.model.pick(.window)
    try await f.wait { f.model.phase == .failed }
    XCTAssertNotNil(f.model.message)
    f.model.retry()
    f.choice.denied = false
    f.choice.substitute = .display
    f.model.pick(.region)
    try await f.wait { f.model.phase == .choosing }
    XCTAssertNil(f.model.sourceName)
    f.model.start()
    f.choice.substitute = nil
    try await f.select()
    f.choice.valid = false
    f.model.start()
    XCTAssertNil(f.model.mode)
    XCTAssertTrue(f.engine.starts.isEmpty)
    f.choice.valid = true
    try await f.select(.display)
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    f.choice.valid = false
    f.controller.validateSelection()
    try await f.wait { f.model.phase == .saved }
    XCTAssertNotNil(f.model.message)
    XCTAssertEqual(f.engine.starts, [.display])
  }

  func testChangedFolderSurvivesRestartAndMissingDriveDoesNotRedirect() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    let drive = f.root.appendingPathComponent("Detached", isDirectory: true)
    try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: false)
    try await f.select()
    f.controller.selectFolder = { _ in drive }
    f.model.chooseDirectory()
    try await f.wait { f.model.directory == drive }
    let restarted = try XCTUnwrap(UserDefaults(suiteName: f.domain))
    XCTAssertEqual(RecordingDestination(defaults: restarted).directory.path, drive.path)
    try FileManager.default.removeItem(at: drive)
    f.model.start()
    try await f.wait { f.model.phase == .choosing && f.model.message != nil }
    XCTAssertFalse(FileManager.default.fileExists(atPath: drive.path))
    XCTAssertTrue(f.engine.starts.isEmpty)
    f.controller.selectFolder = { _ in f.root }
    f.model.chooseDirectory()
    try await f.wait { f.model.directory == f.root }
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    f.model.stop()
    try await f.wait { f.model.phase == .saved }
    XCTAssertEqual(f.model.resultURL?.deletingLastPathComponent().path, f.root.path)
  }

  func testExitDuringStartupWaitsForAcceptedFrameAndFinalization() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.engine.waitForStart = true
    f.engine.waitForStop = true
    try await f.select()
    f.model.start()
    try await f.wait { f.engine.firstFrame != nil }
    XCTAssertNil(f.model.startedAt)
    f.model.toggleAudio()
    XCTAssertTrue(f.model.audioEnabled)
    let leaving = Task { await f.controller.finishForExit() }
    await Task.yield()
    f.engine.firstFrame?.resume()
    try await f.wait { f.engine.finish != nil }
    XCTAssertEqual(f.model.phase, .saving)
    XCTAssertNil(f.model.resultURL)
    f.model.toggleAudio()
    XCTAssertTrue(f.model.audioEnabled)
    XCTAssertEqual(f.engine.audio, [true])
    let timedOut = await f.controller.finishForExit(timeout: .zero)
    XCTAssertFalse(timedOut)
    f.engine.finish?.resume()
    let allowed = await leaving.value
    XCTAssertTrue(allowed)
    XCTAssertEqual(f.engine.stops, 1)
    XCTAssertEqual(f.model.phase, .saved)
  }

  func testImmediateCancellationSkipsDestinationAndCapture() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try await f.select()
    // A destination lookup would now fail. Cancelling in the same actor
    // turn as Start should skip even that access.
    try FileManager.default.removeItem(at: f.root)
    f.model.start()
    f.model.cancel()
    try await f.wait { !f.controller.isBusy }
    XCTAssertEqual(f.model.phase, .idle)
    XCTAssertNil(f.model.message)
    XCTAssertTrue(f.engine.starts.isEmpty)
    XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.path))
  }

  func testClockLossDuringUnmuteDoesNotReportRestoredAudio() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    try await f.select()
    f.model.toggleAudio()
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    f.engine.failAudioChange = true
    f.model.toggleAudio()
    XCTAssertEqual(f.model.phase, .saving)
    XCTAssertFalse(f.model.audioEnabled)
    try await f.wait { f.model.phase == .saved }
    XCTAssertEqual(f.model.message, "clock lost")
    XCTAssertEqual(f.engine.stops, 1)
    XCTAssertEqual(f.engine.audio, [false])
  }

  func testFailurePreservesPartialRecordingAndDoesNotReportSuccess() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.engine.failedStart = true
    try await f.select()
    f.model.start()
    try await f.wait { f.model.phase == .failed }
    XCTAssertNil(f.model.resultURL)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.root.path).isEmpty)
    f.model.retry()
    f.engine.failedStart = false
    f.engine.failedStop = true
    try await f.select()
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    let allowed = await f.controller.finishForExit()
    XCTAssertFalse(allowed)
    XCTAssertEqual(f.model.phase, .failed)
    let recovery = try XCTUnwrap(f.model.resultURL)
    XCTAssertEqual(try Data(contentsOf: recovery), Data([42]))
    XCTAssertTrue(recovery.deletingLastPathComponent().lastPathComponent.hasPrefix(".Pulse-"))
    f.model.retry()
    XCTAssertTrue(FileManager.default.fileExists(atPath: recovery.path))
  }

  func testRetryPreservesAnExplicitMuteUntilANewRecording() async throws {
    let f = try Fixture()
    defer { f.dispose() }
    f.controller.open()
    f.model.toggleAudio()
    f.choice.denied = true
    f.model.pick(.window)
    try await f.wait { f.model.phase == .failed }
    f.model.retry()
    XCTAssertFalse(f.model.audioEnabled)
    f.choice.denied = false
    try await f.select()
    f.model.start()
    try await f.wait { f.model.phase == .recording }
    XCTAssertEqual(f.engine.audio, [false])
    f.model.stop()
    try await f.wait { f.model.phase == .saved }
    f.model.retry()
    XCTAssertTrue(f.model.audioEnabled)
  }

  func testExclusivePublishingAndEmptyOutputCleanup() throws {
    let f = try Fixture()
    defer { f.dispose() }
    let folder = RecordingDestination(directory: f.root)
    let date = Date(timeIntervalSince1970: 100)
    let first = try folder.prepare(date: date)
    let second = try folder.prepare(date: date)
    let empty = try folder.prepare(date: date)
    XCTAssertNotEqual(first.temporary, second.temporary)
    try Data([1]).write(to: first.temporary)
    try Data([2]).write(to: second.temporary)
    try Data().write(to: empty.temporary)
    let one = try first.publish()
    let two = try second.publish()
    XCTAssertEqual(two.lastPathComponent, first.baseName + "-2.mp4")
    XCTAssertEqual(try Data(contentsOf: one), Data([1]))
    XCTAssertEqual(try Data(contentsOf: two), Data([2]))
    XCTAssertThrowsError(try empty.publish())
    XCTAssertNil(empty.recoverAfterFailure())
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.root.path).count, 2)
    f.defaults.removeObject(forKey: RecordingDestination.preference)
    let fallback = RecordingDestination(defaults: f.defaults)
    XCTAssertEqual(fallback.directory.path, URL.moviesDirectory.appending(path: "Pulse").path)
    XCTAssertTrue(fallback.createIfMissing)
  }

  func testRecordingBlocksUpdateAndFinishesOnceBeforeDiscardingDrafts() async {
    var policy = PulseExitPolicy(
      popoverOpen: false, settingsOpen: false, hasUnsavedEdits: false, hasPendingWrites: false)
    XCTAssertTrue(policy.canInstallAutomatically)
    policy.recordingOpen = true
    XCTAssertFalse(policy.canInstallAutomatically)
    policy.recordingOpen = false
    policy.recordingBusy = true
    XCTAssertFalse(policy.canInstallAutomatically)
    policy.hasUnsavedEdits = true
    var allow = false
    var events: [String] = []
    let coordinator = PulseExitCoordinator(
      policy: { policy },
      confirmDiscard: { _ in
        events.append("confirm")
        return true
      },
      discard: { events.append("discard") }, perform: { _ in events.append("exit") },
      finishRecording: {
        events.append("finish")
        if allow { policy.recordingBusy = false }
        return allow
      })
    await coordinator.request(.quit)
    XCTAssertEqual(events, ["finish"])
    allow = true
    await coordinator.request(.restart)
    XCTAssertEqual(events, ["finish", "finish", "confirm", "discard", "exit"])
    XCTAssertFalse(coordinator.isRequestPending)
  }

  func testPermissionDeclarationsExcludeMicrophone() throws {
    let info = try XCTUnwrap(Bundle.main.infoDictionary)
    for key in ["NSScreenCaptureUsageDescription", "NSAudioCaptureUsageDescription"] {
      XCTAssertFalse(try XCTUnwrap(info[key] as? String).isEmpty)
    }
    XCTAssertNil(info["NSMicrophoneUsageDescription"])
  }
}
