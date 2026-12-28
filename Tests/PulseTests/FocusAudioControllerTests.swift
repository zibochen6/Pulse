import Combine
import XCTest

@testable import Pulse

@MainActor
final class FocusAudioControllerTests: XCTestCase {
  func testTimerOwnsExpiryAndRapidCancellationDoesNotChime() throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    let start = ContinuousClock.now
    var now = start
    let timer = FocusTimerController(now: { now }, onCompletion: { audio.completed() })
    let subscription = timer.$isRunning.dropFirst().sink { audio.setRunning($0) }
    defer { subscription.cancel() }

    timer.start()
    now = start.advanced(by: .seconds(20))
    timer.cancel()
    XCTAssertEqual(fixture.loop.stops, [false])
    timer.start()
    now = start.advanced(by: .seconds(1800))
    timer.finishIfDue()
    XCTAssertTrue(fixture.chime.attempts.isEmpty)
    XCTAssertEqual(fixture.loop.starts.count, 2)
    XCTAssertTrue(fixture.loop.starts.allSatisfy(\.seamless))
    now = now.advanced(by: .seconds(20))
    timer.finishIfDue()
    timer.finishIfDue()
    audio.completed()
    XCTAssertEqual(fixture.chime.attempts, [.glass])
    XCTAssertEqual(fixture.loop.stops, [false, false])
    XCTAssertTrue(audio.blocksAutomaticInstall)
    audio.shutdown()
    XCTAssertFalse(audio.blocksAutomaticInstall)
  }

  func testVolumeUpdatesUsePublishedValueAndZeroSilencesOnlyTheLoop() throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    defer { audio.shutdown() }
    audio.setRunning(true)
    audio.setRunning(true)
    XCTAssertEqual(fixture.loop.starts.map(\.volume), [0.35])
    fixture.config.setFocusVolumePercent(87)
    XCTAssertEqual(fixture.loop.volumes, [0.87])
    fixture.config.setFocusVolumePercent(0)
    XCTAssertEqual(fixture.loop.stops, [false])
    fixture.config.setFocusVolumePercent(9)
    XCTAssertEqual(fixture.loop.starts.map(\.volume), [0.35, 0.09])
    fixture.config.setFocusVolumePercent(0)
    fixture.config.setFocusChime(.pop)
    audio.setRunning(false)
    audio.completed()
    XCTAssertEqual(fixture.chime.attempts, [.pop])
    fixture.config.setFocusVolumePercent(55)
    XCTAssertEqual(fixture.loop.starts.count, 2)
  }

  func testSleepResumesOnlyActiveSessionAndOverdueWakeChimesOnce() throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    defer { audio.shutdown() }
    audio.setRunning(true)
    audio.sleep()
    fixture.config.setFocusVolumePercent(42)
    XCTAssertEqual(fixture.loop.stops, [true])
    XCTAssertTrue(fixture.loop.volumes.isEmpty)
    audio.wake()
    audio.wake()
    XCTAssertEqual(fixture.loop.starts.map(\.volume), [0.35, 0.42])
    audio.sleep()
    audio.setRunning(false)
    audio.completed()
    XCTAssertTrue(fixture.chime.attempts.isEmpty)
    XCTAssertTrue(audio.blocksAutomaticInstall)
    audio.wake()
    audio.wake()
    XCTAssertEqual(fixture.loop.starts.count, 2)
    XCTAssertEqual(fixture.chime.attempts, [.glass])
  }

  func testCuePreviewNeverOverlapsAndFallbackPlaysAtMostOnce() throws {
    let fixture = try makeFixture(withDefault: false)
    let audio = fixture.audio
    defer { audio.shutdown() }
    fixture.config.setFocusChime(.bottle)
    audio.setRunning(true)
    XCTAssertTrue(fixture.loop.starts.isEmpty)
    audio.preview()
    audio.preview()
    XCTAssertEqual(fixture.chime.attempts, [.bottle, .bottle])
    fixture.chime.failures = [.bottle]
    audio.setRunning(false)
    audio.completed()
    audio.stopPreview()
    audio.preview()
    XCTAssertEqual(fixture.chime.attempts, [.bottle, .bottle, .bottle, .glass])
    XCTAssertTrue(fixture.chime.playing)
    XCTAssertEqual(fixture.chime.beeps, 0)
    fixture.chime.failures = [.bottle, .glass]
    audio.setRunning(true)
    audio.setRunning(false)
    audio.completed()
    XCTAssertEqual(fixture.chime.beeps, 1)
  }

  func testNaturalCueReleasesUpdateGuard() async throws {
    let fixture = try makeFixture()
    defer { fixture.audio.shutdown() }
    var releases = 0
    fixture.audio.onIdle = { releases += 1 }
    fixture.audio.setRunning(true)
    fixture.audio.setRunning(false)
    fixture.audio.completed()
    XCTAssertTrue(fixture.audio.blocksAutomaticInstall)
    try await waitUntil { !fixture.audio.blocksAutomaticInstall }
    XCTAssertEqual(releases, 1)
  }

  func testChangingSourceRetainsOldCopyWhileFadingAndRejectsLateFailure() async throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    defer { audio.shutdown() }
    let original = try makeAudioFixture(in: fixture.store.directory)
    audio.setRunning(true)
    audio.importAudio(original)
    XCTAssertTrue(audio.hasPendingWrite)
    XCTAssertTrue(audio.blocksAutomaticInstall)
    try await waitUntil { !audio.hasPendingWrite }
    XCTAssertNil(audio.errorMessage)
    XCTAssertEqual(audio.customName, original.lastPathComponent)
    XCTAssertEqual(fixture.loop.starts.map(\.seamless), [true, false])
    let old = try XCTUnwrap(fixture.loop.starts.last?.url)
    XCTAssertNotEqual(old, original)
    audio.restoreDefault()
    try await waitUntil { !audio.isImporting }
    XCTAssertEqual(fixture.loop.starts.map(\.seamless), [true, false, true])
    XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
    fixture.loop.starts[1].fail()
    XCTAssertNil(audio.errorMessage)
    fixture.loop.starts.removeFirst(2)
    XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
    XCTAssertTrue(fixture.store.hasDefault)
    fixture.loop.starts[0].fail()
    XCTAssertNotNil(audio.errorMessage)
    audio.clearError()
    audio.setRunning(false)
    audio.setRunning(true)
    fixture.loop.starts[0].fail()
    XCTAssertNil(audio.errorMessage)
  }

  func testImportFinishingAfterStopCannotRestartOrLeavePendingWrite() async throws {
    let fixture = try makeFixture(withDefault: false)
    let audio = fixture.audio
    defer { audio.shutdown() }
    let original = try makeAudioFixture(in: fixture.store.directory)
    audio.setRunning(true)
    audio.importAudio(original)
    audio.setRunning(false)
    try await waitUntil { !audio.hasPendingWrite }
    XCTAssertFalse(audio.blocksAutomaticInstall)
    XCTAssertTrue(fixture.loop.starts.isEmpty)
    audio.setRunning(true)
    XCTAssertEqual(fixture.loop.starts.count, 1)
    audio.importAudio(fixture.store.defaultURL)
    try await waitUntil { !audio.hasPendingWrite }
    XCTAssertNotNil(audio.errorMessage)
    XCTAssertEqual(audio.customName, original.lastPathComponent)
    XCTAssertEqual(fixture.loop.starts.count, 1)
    XCTAssertTrue(fixture.loop.stops.isEmpty)
    audio.restoreDefault()
    try await waitUntil { !audio.hasPendingWrite }
    XCTAssertNotNil(audio.errorMessage)
    XCTAssertEqual(audio.customName, original.lastPathComponent)
  }

  func testPlaybackRetryClearsOnlyThePreviousPlaybackError() async throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    defer { audio.shutdown() }
    audio.setRunning(true)
    fixture.loop.starts[0].fail()
    XCTAssertNotNil(audio.errorMessage)
    fixture.config.setFocusVolumePercent(53)
    XCTAssertEqual(fixture.loop.starts.map(\.volume), [0.35, 0.53])
    XCTAssertNil(audio.errorMessage)

    audio.importAudio(fixture.store.directory.appendingPathComponent("missing.wav"))
    try await waitUntil { !audio.hasPendingWrite }
    let importError = try XCTUnwrap(audio.errorMessage)
    audio.setRunning(false)
    audio.setRunning(true)
    XCTAssertEqual(audio.errorMessage, importError)
  }

  func testShutdownCancelsImportAndRejectsNewPlayback() async throws {
    let fixture = try makeFixture()
    let audio = fixture.audio
    let original = try makeAudioFixture(in: fixture.store.directory)
    audio.setRunning(true)
    audio.importAudio(original)
    audio.cancelImport()
    audio.shutdown()
    try await waitUntil { !audio.hasPendingWrite }
    audio.preview()
    audio.setRunning(false)
    audio.completed()
    fixture.loop.starts[0].fail()
    XCTAssertTrue(fixture.chime.attempts.isEmpty)
    XCTAssertEqual(fixture.loop.starts.count, 1)
    XCTAssertEqual(fixture.loop.stops, [true])
    XCTAssertNil(audio.errorMessage)
    XCTAssertFalse(audio.blocksAutomaticInstall)
  }

  func testNonLiveControllerDoesNotReadOrImportFiles() throws {
    let fixture = try makeFixture()
    let audio = FocusAudioController(config: fixture.config, live: false)
    audio.importAudio(fixture.store.defaultURL)
    audio.preview()
    audio.setRunning(true)
    audio.setRunning(false)
    audio.completed()
    XCTAssertFalse(audio.hasDefault)
    XCTAssertFalse(audio.isImporting)
    XCTAssertFalse(audio.blocksAutomaticInstall)
    XCTAssertNil(audio.customName)
    XCTAssertNil(audio.errorMessage)
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    while !condition(), ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition())
  }

  private func makeFixture(withDefault: Bool = true) throws -> (
    audio: FocusAudioController, config: AppConfig, store: FocusAudioStore, loop: Loop,
    chime: Chime
  ) {
    let suite = "FocusAudioTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
    let config = AppConfig(defaults: defaults, loginItemService: Login())
    let store = try makeAudioTestStore()
    if withDefault { try makeAudioFixture(in: store.directory, name: "rain.wav") }
    let loop = Loop()
    let chime = Chime()
    let audio = FocusAudioController(
      config: config, store: store, player: loop, chimePlayer: chime)
    return (audio, config, store, loop, chime)
  }

  private struct Login: LoginItemManaging {
    let status = LoginItemStatus.notRegistered
    func setEnabled(_ enabled: Bool) throws { XCTFail("Unexpected login change") }
  }

  private final class Loop: FocusLoopPlaying {
    struct Start {
      let url: URL
      let seamless: Bool
      let volume: Float
      let fail: @MainActor @Sendable () -> Void
    }
    var starts: [Start] = []
    var volumes: [Float] = []
    var stops: [Bool] = []

    func play(
      url: URL, seamless: Bool, volume: Float,
      onFailure: @escaping @MainActor @Sendable () -> Void
    ) {
      starts.append(Start(url: url, seamless: seamless, volume: volume, fail: onFailure))
    }
    func setVolume(_ volume: Float) { volumes.append(volume) }
    func stop(immediate: Bool) { stops.append(immediate) }
  }

  private final class Chime: FocusChimePlaying {
    var failures = Set<FocusChime>()
    var attempts: [FocusChime] = []
    var beeps = 0
    var playing = false

    func play(_ chime: FocusChime) -> TimeInterval? {
      XCTAssertFalse(playing)
      attempts.append(chime)
      guard !failures.contains(chime) else { return nil }
      playing = true
      return 0.1
    }

    func beep() { beeps += 1 }
    func stop() { playing = false }
  }
}
