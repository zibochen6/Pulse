import AVFAudio
import XCTest

@testable import Pulse

final class FocusAudioStoreTests: XCTestCase {
  func testImportOwnsCopyAndSurvivesSourceMoveAndStoreRecreation() throws {
    let store = try makeAudioTestStore()
    XCTAssertNil(store.selected)
    XCTAssertFalse(store.hasDefault)
    let original = try makeAudioFixture(in: store.directory, name: "Sun · 雨声 100%.wav")
    let expected = try Data(contentsOf: original)
    let selected = try store.importAudio(original)
    let copy = store.url(for: selected)
    XCTAssertNotEqual(copy, original)
    XCTAssertEqual(try Data(contentsOf: original), expected)
    try FileManager.default.moveItem(
      at: original, to: store.directory.appendingPathComponent("renamed.wav"))
    let reopened = FocusAudioStore(directory: store.directory)
    XCTAssertEqual(reopened.selected, selected)
    XCTAssertEqual(try Data(contentsOf: copy), expected)
    XCTAssertFalse(copy.lastPathComponent.contains("Sun"))
    XCTAssertThrowsError(try store.restoreDefault())
    XCTAssertEqual(store.selected, selected)
  }

  func testInvalidInputsDoNotReplaceOriginalOrLeaveUncommittedCopies() throws {
    let store = try makeAudioTestStore()
    let original = try makeAudioFixture(in: store.directory)
    let selected = try store.importAudio(original)
    let damaged = store.directory.appendingPathComponent("damaged.wav")
    try Data("not audio".utf8).write(to: damaged)
    let empty = store.directory.appendingPathComponent("empty.m4a")
    try Data().write(to: empty)
    let link = store.directory.appendingPathComponent("link.wav")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
    let before = try directoryEntries(store)
    for bad in [store.defaultURL, damaged, empty, link, store.directory] {
      XCTAssertThrowsError(try store.importAudio(bad))
      XCTAssertEqual(store.selected, selected)
      XCTAssertEqual(try directoryEntries(store), before)
    }
    try Data("broken rain".utf8).write(to: store.defaultURL)
    XCTAssertThrowsError(try store.restoreDefault())
    XCTAssertEqual(store.selected, selected)
    XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: store.url(for: selected)))
  }

  func testFailedManifestCommitDoesNotLeakCandidateOrRemoveDirectory() throws {
    let store = try makeAudioTestStore()
    let original = try makeAudioFixture(in: store.directory)
    let occupied = store.directory.appendingPathComponent("current.json")
    try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
    try Data([42]).write(to: occupied.appendingPathComponent("marker"))
    let before = try directoryEntries(store)
    XCTAssertThrowsError(try store.importAudio(original))
    XCTAssertEqual(try directoryEntries(store), before)
    XCTAssertEqual(try Data(contentsOf: occupied.appendingPathComponent("marker")), Data([42]))
  }

  func testNonFiniteSamplesLateInSecondChannelDoNotReplaceGoodAudio() throws {
    let store = try makeAudioTestStore()
    let selected = try store.importAudio(makeAudioFixture(in: store.directory))
    for invalid: Float in [.nan, .infinity] {
      let damaged = try makeAudioFixture(
        in: store.directory, name: "damaged.wav", lastSample: invalid)
      let before = try directoryEntries(store)
      XCTAssertThrowsError(try store.importAudio(damaged))
      XCTAssertEqual(store.selected, selected)
      XCTAssertEqual(try directoryEntries(store), before)
    }
  }

  func testRestoreClearsSelectionAndKeepsOriginalAndDefault() throws {
    let store = try makeAudioTestStore()
    let original = try makeAudioFixture(in: store.directory)
    try FileManager.default.copyItem(at: original, to: store.defaultURL)
    XCTAssertTrue(store.hasDefault)
    try store.importAudio(original)
    try store.restoreDefault()
    XCTAssertNil(store.selected)
    XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: store.defaultURL))
  }

  func testDamagedManifestCannotSelectOrDeleteFilesOutsideStore() throws {
    let store = try makeAudioTestStore()
    let url = store.directory.appendingPathComponent("current.json")
    let selection = FocusAudioStore.Selection(id: UUID(), name: "../../other.wav")
    try JSONEncoder().encode(selection).write(to: url)
    XCTAssertNil(store.selected)
    XCTAssertEqual(
      store.url(for: selection).deletingLastPathComponent().standardizedFileURL.path,
      store.directory.standardizedFileURL.path)
    try Data([0, 1, 2]).write(to: url)
    XCTAssertNil(store.selected)
  }

  private func directoryEntries(_ store: FocusAudioStore) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: store.directory.path))
  }
}

extension XCTestCase {
  func makeAudioTestStore() throws -> FocusAudioStore {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    addTeardownBlock { try FileManager.default.removeItem(at: root) }
    return FocusAudioStore(directory: root)
  }

  @discardableResult
  func makeAudioFixture(
    in directory: URL, name: String = "stream.wav", lastSample: Float = 0
  ) throws -> URL {
    let url = directory.appendingPathComponent(name)
    let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
    let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24576))
    buffer.frameLength = buffer.frameCapacity
    let samples = try XCTUnwrap(buffer.floatChannelData)
    for channel in 0..<Int(format.channelCount) {
      samples[channel].initialize(repeating: 0, count: Int(buffer.frameLength))
    }
    samples[1][Int(buffer.frameLength) - 1] = lastSample
    var settings = format.settings
    settings[AVLinearPCMIsNonInterleaved] = false
    try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
    return url
  }
}
