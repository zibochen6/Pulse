import Foundation
import XCTest

@testable import Pulse

@MainActor
final class LocalTaskInteractionStorageTests: XCTestCase {
  private func storageURL() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseInteractionStorage-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return directory.appendingPathComponent("tasks.json")
  }

  private func seed(_ document: LocalTaskDocument, at url: URL) throws -> Data {
    // Retain deliberately noncanonical formatting to verify the backup copies
    // source bytes, rather than decoding and encoding the legacy document.
    let bytes = Data("\n  ".utf8) + (try JSONEncoder().encode(document)) + Data("\n".utf8)
    try bytes.write(to: url, options: .atomic)
    return bytes
  }

  private func assertError(
    _ expected: LocalTaskStoreError,
    operation: () async throws -> LocalTaskSnapshot,
    file: StaticString = #filePath, line: UInt = #line
  ) async {
    do {
      _ = try await operation()
      XCTFail("Expected \(expected)", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? LocalTaskStoreError, expected, file: file, line: line)
    }
  }

  private func taskReceipt(_ receipt: LocalDeletionReceipt?) throws -> LocalTaskDeletionReceipt {
    guard case .task(let taskReceipt) = try XCTUnwrap(receipt) else {
      XCTFail("Expected a task deletion")
      throw LocalTaskStoreError.taskMissing
    }
    return taskReceipt
  }

  func testStandaloneTagRetryKeepsEmptyListAndRejectsMultipleDestinationsAtomically() async throws {
    let url = try storageURL()
    let store = LocalTaskStore(fileURL: url)
    let id = UUID()
    let created = try await store.mutate(.createTag(id: id, name: "  Work  ")).document
    XCTAssertEqual(created.tags, [TaskTag(id: id, name: "Work")])
    XCTAssertTrue(created.tasks.isEmpty)
    let bytes = try Data(contentsOf: url)
    let retried = try await store.mutate(.createTag(id: id, name: " work ")).document
    XCTAssertEqual(retried, created)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    await assertError(.duplicateTag) {
      try await store.mutate(.createTag(id: UUID(), name: " WORK "))
    }
    await assertError(.reservedTag) {
      try await store.mutate(.createTag(id: UUID(), name: " ToDo "))
    }
    await assertError(.reservedTag) {
      try await store.mutate(.renameTag(id: id, name: "Todo"))
    }
    await assertError(.multipleLists) {
      try await store.mutate(
        .saveTask(id: nil, text: "Invalid", tagIDs: [id], newTagNames: ["New"]))
    }
    await assertError(.multipleLists) {
      try await store.mutate(
        .saveTask(id: nil, text: "Invalid", tagIDs: [], newTagNames: ["One", "Two"]))
    }
    XCTAssertEqual(try Data(contentsOf: url), bytes)
  }

  func testCanonicalListsRereadExternalEditsWithoutRewritingOrBackingUp() async throws {
    let url = try storageURL()
    let tags = (0..<100).map { TaskTag(name: "List \($0)") }
    let task = LocalTask(text: "Last list", tagIDs: [tags[99].id])
    var document = LocalTaskDocument(tasks: [LocalTask(text: "Todo"), task], tags: tags)
    let store = LocalTaskStore(fileURL: url, writer: InteractionNoWriteWriter())
    _ = try seed(document, at: url)
    let loaded = try await store.load()
    XCTAssertEqual(loaded.document, document)

    document.tasks[1].tagIDs = [tags[0].id]
    let bytes = try seed(document, at: url)
    let reset = try await store.mutate(.resetRepeatingTasks(today: .now))
    XCTAssertEqual(reset.document, document)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.compatibilityBackupURL.path))
  }

  func testMultipleMembershipAloneTriggersMigrationOnlyAfterFullValidation() async throws {
    let url = try storageURL()
    let work = TaskTag(name: "Work")
    let home = TaskTag(name: "Home")
    let multiple = LocalTask(text: "Two lists", tagIDs: [work.id, home.id])
    let dangling = LocalTask(text: "Invalid", tagIDs: [UUID()])
    let store = LocalTaskStore(fileURL: url)
    var document = LocalTaskDocument(tasks: [multiple, dangling], tags: [work, home])
    let corrupt = try seed(document, at: url)
    await assertError(.corruptDocument) { try await store.load() }
    XCTAssertEqual(try Data(contentsOf: url), corrupt)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.compatibilityBackupURL.path))

    document.tasks.removeLast()
    let original = try seed(document, at: url)
    let migrated = try await store.load()
    document.tasks[0].tagIDs = [work.id]
    XCTAssertEqual(migrated.document, document)
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), original)
  }

  func testLegacyNormalizationUsesOriginalTagOrderAndBacksUpExactBytesOnce() async throws {
    let url = try storageURL()
    let work = TaskTag(name: "Work")
    let todo = TaskTag(name: " tOdO ")
    let home = TaskTag(name: "Home")
    let day = Calendar.current.startOfDay(for: Date())
    let original = LocalTaskDocument(
      tasks: [
        LocalTask(text: "Unclassified 1"), LocalTask(text: "Unclassified 2"),
        LocalTask(text: "Unclassified 3"), LocalTask(text: "Unclassified 4"),
        LocalTask(
          text: "First custom wins", completed: true, tagIDs: [home.id, work.id],
          repeatsDaily: true, lastCompletedDay: day),
        LocalTask(text: "Legacy Todo wins", tagIDs: [home.id, todo.id]),
        LocalTask(text: "Legacy Todo only", tagIDs: [todo.id]),
      ], tags: [work, todo, home])
    let bytes = try seed(original, at: url)
    let store = LocalTaskStore(fileURL: url)
    var expected = original
    expected.tags = [work, home]
    expected.tasks[4].tagIDs = [work.id]
    expected.tasks[5].tagIDs = []
    expected.tasks[6].tagIDs = []
    let normalized = try await store.load().document
    XCTAssertEqual(normalized, expected)
    XCTAssertEqual(normalized.tasks.filter { $0.tagIDs.isEmpty }.count, 6)
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), bytes)
    let normalizedBytes = try Data(contentsOf: url)
    // A writer that always fails proves a normalized reload writes neither
    // source nor backup. A harmless no-op mutation must likewise avoid writes.
    let readOnlyStore = LocalTaskStore(fileURL: url, writer: InteractionNoWriteWriter())
    let loaded = try await readOnlyStore.load().document
    let noOp = try await readOnlyStore.mutate(.deleteTask(UUID())).document
    XCTAssertEqual(loaded, expected)
    XCTAssertEqual(noOp, expected)
    XCTAssertEqual(try Data(contentsOf: url), normalizedBytes)
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), bytes)
  }

  func testBackupThrowNoOpAndWrongBytesNeverReplaceOriginal() async throws {
    for mode in InteractionBackupFaultWriter.Mode.allCases {
      let url = try storageURL()
      let todo = TaskTag(name: "Todo")
      let bytes = try seed(
        LocalTaskDocument(tasks: [LocalTask(text: "Keep", tagIDs: [todo.id])], tags: [todo]),
        at: url)
      let store = LocalTaskStore(fileURL: url, writer: InteractionBackupFaultWriter(mode: mode))
      await assertError(.backupFailed) { try await store.load() }
      XCTAssertEqual(try Data(contentsOf: url), bytes, "Backup fault: \(mode)")
    }
  }

  func testDifferentExistingBackupIsPreservedAndBlocksNormalization() async throws {
    let url = try storageURL()
    let todo = TaskTag(name: "Todo")
    let bytes = try seed(LocalTaskDocument(tags: [todo]), at: url)
    let store = LocalTaskStore(fileURL: url)
    let previousBackup = Data("previous original file".utf8)
    try previousBackup.write(to: store.compatibilityBackupURL)
    await assertError(.backupFailed) { try await store.load() }
    await assertError(.backupFailed) {
      try await store.mutate(.createTag(id: UUID(), name: "Work"))
    }
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), previousBackup)
  }

  func testNormalizationCommittedBeforeVerificationFailureRecoversWithoutReplacingBackup()
    async throws
  {
    let url = try storageURL()
    let todo = TaskTag(name: "Todo")
    let task = LocalTask(text: "Recover", completed: true, tagIDs: [todo.id])
    let bytes = try seed(LocalTaskDocument(tasks: [task], tags: [todo]), at: url)
    let store = LocalTaskStore(fileURL: url, writer: InteractionNormalizationWriter())
    await assertError(.verificationFailed) { try await store.load() }
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), bytes)
    var expectedTask = task
    expectedTask.tagIDs = []
    let recovered = try await LocalTaskStore(fileURL: url).load().document
    XCTAssertEqual(recovered, LocalTaskDocument(tasks: [expectedTask]))
    XCTAssertEqual(try Data(contentsOf: store.compatibilityBackupURL), bytes)
    let sourceAfterRecovery = try Data(contentsOf: url)
    _ = try await store.load()
    XCTAssertEqual(try Data(contentsOf: url), sourceAfterRecovery)
  }

  func testDeleteReceiptUsesLatestTransactionAndUndoPreservesInterveningEdits() async throws {
    let url = try storageURL()
    let first = LocalTask(text: "First")
    let target = LocalTask(text: "Stale target")
    let last = LocalTask(text: "Last")
    _ = try seed(LocalTaskDocument(tasks: [first, target, last]), at: url)
    let store = LocalTaskStore(fileURL: url)
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    let otherStore = LocalTaskStore(fileURL: url)
    _ = try await otherStore.mutate(.deleteTask(first.id))
    _ = try await otherStore.mutate(
      .saveTask(
        id: target.id, text: "Latest target", tagIDs: [], newTagNames: [], repeatsDaily: true))
    let completed = try await otherStore.mutate(
      .completeRepeating(taskID: target.id, completedAt: Date())
    ).document.tasks[0]
    let deleted = await controller.deleteTask(id: target.id)
    XCTAssertTrue(deleted)
    let receipt = try taskReceipt(controller.deletionHistory.last)
    XCTAssertEqual(receipt.task, completed)
    XCTAssertEqual(receipt.index, 0)
    XCTAssertNil(receipt.previousID)
    XCTAssertEqual(receipt.nextID, last.id)
    _ = try await otherStore.mutate(
      .saveTask(id: last.id, text: "Later edit survives", tagIDs: [], newTagNames: []))
    let restored = await controller.undoDeletion()
    XCTAssertTrue(restored)
    XCTAssertEqual(controller.document?.tasks.map(\.id), [target.id, last.id])
    XCTAssertEqual(controller.document?.tasks[0], completed)
    XCTAssertEqual(controller.document?.tasks[1].text, "Later edit survives")
  }

  func testRestoreFallsBackToTodoAndRejectsConflictingIDWithoutOverwriting() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Work")
    let before = LocalTask(text: "Before")
    let target = LocalTask(text: "Deleted", completed: true, tagIDs: [tag.id])
    let after = LocalTask(text: "After")
    _ = try seed(LocalTaskDocument(tasks: [before, target, after], tags: [tag]), at: url)
    let store = LocalTaskStore(fileURL: url)
    let deleted = try await store.mutate(.deleteTask(target.id))
    let receipt = try XCTUnwrap(deleted.deletionReceipt)
    _ = try await store.mutate(.deleteTag(tag.id))
    _ = try await store.mutate(.deleteTask(after.id))
    let restored = try await store.mutate(.restoreTask(receipt)).document
    var untaggedTarget = target
    untaggedTarget.tagIDs = []
    XCTAssertEqual(restored.tasks, [before, untaggedTarget])
    XCTAssertTrue(restored.tags.isEmpty)
    let bytes = try Data(contentsOf: url)
    _ = try await store.mutate(.restoreTask(receipt))
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    _ = try await store.mutate(
      .saveTask(id: target.id, text: "Newer contents", tagIDs: [], newTagNames: []))
    let conflictingBytes = try Data(contentsOf: url)
    await assertError(.taskConflict) { try await store.mutate(.restoreTask(receipt)) }
    XCTAssertEqual(try Data(contentsOf: url), conflictingBytes)
  }

  func testFailedDeleteWithConfirmedPresenceDoesNotDuplicateHistoryOnRetry() async throws {
    try await checkDeleteRetryHistory(fault: .noWrite, failReload: false)
  }

  func testFailedDeleteWithFailedReloadDoesNotDuplicateHistoryOnRetry() async throws {
    try await checkDeleteRetryHistory(fault: .noWrite, failReload: true)
  }

  func testCommittedDeleteWithFailedReloadIsRecoveredByRetryWithOneReceipt() async throws {
    try await checkDeleteRetryHistory(fault: .trailingWhitespace, failReload: true)
  }

  private func checkDeleteRetryHistory(
    fault: InteractionFaultStore.Fault, failReload: Bool
  ) async throws {
    let url = try storageURL()
    let task = LocalTask(text: "Delete once")
    _ = try seed(LocalTaskDocument(tasks: [task]), at: url)
    let store = InteractionFaultStore(
      fileURL: url, faults: [fault, .atomic], failReloadAfter: failReload ? [1] : [])
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    _ = await controller.deleteTask(id: task.id)
    if fault == .noWrite { XCTAssertTrue(controller.deletionHistory.isEmpty) }
    let retried = await controller.deleteTask(id: task.id)
    XCTAssertTrue(retried)
    XCTAssertEqual(controller.document?.tasks, [])
    XCTAssertEqual(controller.deletionHistory.count, 1)
    XCTAssertEqual(try taskReceipt(controller.deletionHistory.first).task, task)
    let restored = await controller.undoDeletion()
    XCTAssertTrue(restored)
    XCTAssertEqual(controller.document?.tasks, [task])
    XCTAssertTrue(controller.deletionHistory.isEmpty)
  }

  func testRestoreCommittedBeforeVerificationFailureRetainsReceiptAndRetriesWithoutDuplicate()
    async throws
  {
    let url = try storageURL()
    let task = LocalTask(text: "Restore once")
    _ = try seed(LocalTaskDocument(tasks: [task]), at: url)
    let store = InteractionFaultStore(
      fileURL: url, faults: [.atomic, .trailingWhitespace, .atomic])
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    let deleted = await controller.deleteTask(id: task.id)
    XCTAssertTrue(deleted)
    let receipt = try XCTUnwrap(controller.deletionHistory.last)
    let firstRestore = await controller.undoDeletion()
    XCTAssertFalse(firstRestore)
    XCTAssertEqual(controller.document?.tasks, [task])
    XCTAssertEqual(controller.deletionHistory, [receipt])
    let retried = await controller.undoDeletion()
    XCTAssertTrue(retried)
    XCTAssertEqual(controller.document?.tasks, [task])
    XCTAssertTrue(controller.deletionHistory.isEmpty)
    let disk = try await LocalTaskStore(fileURL: url).load().document
    XCTAssertEqual(disk.tasks, [task])
  }

  func testHistoryKeepsLatestTwentyAndRestoresInOriginalRelativeOrder() async throws {
    let url = try storageURL()
    let tasks = (0..<22).map { LocalTask(text: "Task \($0)") }
    _ = try seed(LocalTaskDocument(tasks: tasks), at: url)
    let controller = LocalTaskController(store: LocalTaskStore(fileURL: url))
    await controller.refresh()
    for task in tasks {
      let deleted = await controller.deleteTask(id: task.id)
      XCTAssertTrue(deleted)
    }
    XCTAssertEqual(
      try controller.deletionHistory.map { try taskReceipt($0).task.id },
      Array(tasks.dropFirst(2)).map(\.id))
    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 20)
    for task in tasks.dropFirst(2).reversed() {
      XCTAssertEqual(try taskReceipt(controller.deletionHistory.last).task.id, task.id)
      let restored = await controller.undoDeletion()
      XCTAssertTrue(restored)
    }
    XCTAssertEqual(controller.document?.tasks, Array(tasks.dropFirst(2)))
    XCTAssertTrue(controller.deletionHistory.isEmpty)
  }

  func testListReceiptUsesLatestNameMembershipAndTaskContents() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Old name")
    let target = LocalTask(text: "Old contents", tagIDs: [tag.id])
    let moved = LocalTask(text: "Moved away", tagIDs: [tag.id])
    _ = try seed(LocalTaskDocument(tasks: [target, moved], tags: [tag]), at: url)
    let store = LocalTaskStore(fileURL: url)
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    _ = try await store.mutate(.renameTag(id: tag.id, name: "Current name"))
    _ = try await store.mutate(
      .saveTask(
        id: target.id, text: "Current contents", tagIDs: [tag.id], newTagNames: [],
        repeatsDaily: true))
    _ = try await store.mutate(.completeRepeating(taskID: target.id, completedAt: Date()))
    _ = try await store.mutate(
      .saveTask(id: moved.id, text: moved.text, tagIDs: [], newTagNames: []))
    let current = try await store.mutate(
      .saveTask(id: nil, text: "Added after refresh", tagIDs: [tag.id], newTagNames: [])
    ).document
    let deleted = await controller.deleteTag(id: tag.id)
    XCTAssertTrue(deleted)
    guard case .tag(let receipt) = try XCTUnwrap(controller.deletionHistory.last) else {
      return XCTFail("Expected whole-list receipt")
    }
    XCTAssertEqual(receipt.tag.name, "Current name")
    XCTAssertEqual(receipt.tasks.map(\.task), [current.tasks[0], current.tasks[2]])
    XCTAssertEqual(controller.document?.tasks, [current.tasks[1]])
    let restored = await controller.undoDeletion()
    XCTAssertTrue(restored)
    XCTAssertEqual(controller.document, current)
  }

  func testListDeleteFailuresRecoverOneReceiptForEmptyAndPopulatedLists() async throws {
    for taskCount in [0, 2] {
      for fault in [InteractionFaultStore.Fault.noWrite, .trailingWhitespace] {
        for failReload in [false, true] {
          let url = try storageURL()
          let tag = TaskTag(name: "Work")
          let tasks = (0..<taskCount).map { LocalTask(text: "Task \($0)", tagIDs: [tag.id]) }
          let original = LocalTaskDocument(tasks: tasks, tags: [tag])
          _ = try seed(original, at: url)
          let store = InteractionFaultStore(
            fileURL: url, faults: [fault, .atomic], failReloadAfter: failReload ? [1] : [])
          let controller = LocalTaskController(store: store)
          await controller.refresh()
          _ = await controller.deleteTag(id: tag.id)
          if fault == .noWrite { XCTAssertTrue(controller.deletionHistory.isEmpty) }
          let retry = await controller.deleteTag(id: tag.id)
          XCTAssertTrue(retry)
          XCTAssertEqual(controller.document, LocalTaskDocument())
          XCTAssertEqual(controller.deletionHistory.count, 1)
          guard case .tag(let receipt) = try XCTUnwrap(controller.deletionHistory.last) else {
            return XCTFail("Retry must retain a whole-list receipt")
          }
          XCTAssertEqual(receipt.tag, tag)
          XCTAssertEqual(receipt.tasks.map(\.task), tasks)
          let restored = await controller.undoDeletion()
          XCTAssertTrue(restored)
          XCTAssertEqual(controller.document, original)
          XCTAssertTrue(controller.deletionHistory.isEmpty)
        }
      }
    }
  }

  func testListRestorePostWriteFailureRetainsReceiptAndRetriesIdempotently() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Work")
    let tasks = [
      LocalTask(text: "One", tagIDs: [tag.id]), LocalTask(text: "Two", tagIDs: [tag.id]),
    ]
    let original = LocalTaskDocument(tasks: tasks, tags: [tag])
    _ = try seed(original, at: url)
    let store = InteractionFaultStore(
      fileURL: url, faults: [.atomic, .trailingWhitespace, .atomic])
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    let deleted = await controller.deleteTag(id: tag.id)
    XCTAssertTrue(deleted)
    let history = controller.deletionHistory
    let firstRestore = await controller.undoDeletion()
    XCTAssertFalse(firstRestore)
    XCTAssertEqual(controller.document, original)
    XCTAssertEqual(controller.deletionHistory, history)
    let retried = await controller.undoDeletion()
    XCTAssertTrue(retried)
    XCTAssertEqual(controller.document, original)
    XCTAssertTrue(controller.deletionHistory.isEmpty)
  }

  func testTwoAmbiguousListDeleteAttemptsRestoreNewestTransactionContents() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Original list")
    let task = LocalTask(text: "Original task", tagIDs: [tag.id])
    _ = try seed(LocalTaskDocument(tasks: [task], tags: [tag]), at: url)
    let storage = InteractionFaultStore(
      fileURL: url, faults: [.noWrite, .trailingWhitespace, .atomic], failReloadAfter: [1, 2])
    let controller = LocalTaskController(store: storage)
    await controller.refresh()
    let firstAttempt = await controller.deleteTag(id: tag.id)
    XCTAssertFalse(firstAttempt)
    XCTAssertTrue(controller.deletionHistory.isEmpty)

    let otherStore = LocalTaskStore(fileURL: url)
    _ = try await otherStore.mutate(.renameTag(id: tag.id, name: "Current list"))
    _ = try await otherStore.mutate(
      .saveTask(
        id: task.id, text: "Current task", tagIDs: [tag.id], newTagNames: [], repeatsDaily: true))
    _ = try await otherStore.mutate(.completeRepeating(taskID: task.id, completedAt: Date()))
    let latest = try await otherStore.mutate(
      .saveTask(id: nil, text: "Added between attempts", tagIDs: [tag.id], newTagNames: [])
    ).document
    let secondAttempt = await controller.deleteTag(id: tag.id)
    XCTAssertFalse(secondAttempt)
    XCTAssertTrue(controller.deletionHistory.isEmpty)
    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 1)
    guard case .tag(let receipt) = try XCTUnwrap(controller.deletionHistory.last) else {
      return XCTFail("Expected the latest whole-list receipt")
    }
    XCTAssertEqual(receipt.tag, latest.tags[0])
    XCTAssertEqual(receipt.tasks.map(\.task), latest.tasks)
    let restored = await controller.undoDeletion()
    XCTAssertTrue(restored)
    XCTAssertEqual(controller.document, latest)
    let disk = try await otherStore.load().document
    XCTAssertEqual(disk, latest)
  }

  func testTwoAmbiguousTaskDeleteAttemptsRestoreNewestTransactionContents() async throws {
    let url = try storageURL()
    let task = LocalTask(text: "Original")
    _ = try seed(LocalTaskDocument(tasks: [task]), at: url)
    let storage = InteractionFaultStore(
      fileURL: url, faults: [.noWrite, .trailingWhitespace, .atomic], failReloadAfter: [1, 2])
    let controller = LocalTaskController(store: storage)
    await controller.refresh()
    let firstAttempt = await controller.deleteTask(id: task.id)
    XCTAssertFalse(firstAttempt)
    let otherStore = LocalTaskStore(fileURL: url)
    let latest = try await otherStore.mutate(
      .saveTask(id: task.id, text: "Current", tagIDs: [], newTagNames: [], repeatsDaily: true)
    ).document
    let secondAttempt = await controller.deleteTask(id: task.id)
    XCTAssertFalse(secondAttempt)
    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 1)
    XCTAssertEqual(try taskReceipt(controller.deletionHistory.last).task, latest.tasks[0])
    let restored = await controller.undoDeletion()
    XCTAssertTrue(restored)
    XCTAssertEqual(controller.document, latest)
  }

  func testExternallyRestoredListDeletedAgainKeepsBothConfirmedOperations() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Work")
    let task = LocalTask(text: "Original", tagIDs: [tag.id])
    _ = try seed(LocalTaskDocument(tasks: [task], tags: [tag]), at: url)
    let storage = InteractionFaultStore(
      fileURL: url, faults: [.atomic, .trailingWhitespace, .atomic], failReloadAfter: [2])
    let controller = LocalTaskController(store: storage)
    await controller.refresh()
    let firstDeleted = await controller.deleteTag(id: tag.id)
    XCTAssertTrue(firstDeleted)
    guard case .tag(let firstReceipt) = try XCTUnwrap(controller.deletionHistory.last) else {
      return XCTFail("Expected first list receipt")
    }
    let otherStore = LocalTaskStore(fileURL: url)
    _ = try await otherStore.mutate(.restoreTag(firstReceipt))
    let latest = try await otherStore.mutate(
      .saveTask(id: task.id, text: "Second version", tagIDs: [tag.id], newTagNames: [])
    ).document
    await controller.refresh()
    let secondAttempt = await controller.deleteTag(id: tag.id)
    XCTAssertFalse(secondAttempt)
    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 2)
    XCTAssertEqual(controller.deletionHistory.first, .tag(firstReceipt))
    guard case .tag(let secondReceipt) = try XCTUnwrap(controller.deletionHistory.last) else {
      return XCTFail("Expected a separate second list receipt")
    }
    XCTAssertNotEqual(secondReceipt.id, firstReceipt.id)
    XCTAssertEqual(secondReceipt.tasks.map(\.task), latest.tasks)
    let newestRestored = await controller.undoDeletion()
    XCTAssertTrue(newestRestored)
    XCTAssertEqual(controller.document, latest)
    XCTAssertEqual(controller.deletionHistory, [.tag(firstReceipt)])
    let olderRestore = await controller.undoDeletion()
    XCTAssertFalse(olderRestore)
    XCTAssertEqual(controller.document, latest)
    XCTAssertEqual(controller.deletionHistory, [.tag(firstReceipt)])
  }

  func testListRestoreConflictRetainsReceiptUntilConflictIsResolved() async throws {
    let url = try storageURL()
    let tag = TaskTag(name: "Work")
    let original = LocalTaskDocument(tasks: [LocalTask(text: "One", tagIDs: [tag.id])], tags: [tag])
    _ = try seed(original, at: url)
    let store = LocalTaskStore(fileURL: url)
    let controller = LocalTaskController(store: store)
    await controller.refresh()
    let deleted = await controller.deleteTag(id: tag.id)
    XCTAssertTrue(deleted)
    let history = controller.deletionHistory
    let conflict = TaskTag(name: "WORK")
    _ = try await store.mutate(.createTag(id: conflict.id, name: conflict.name))
    let bytes = try Data(contentsOf: url)
    let blocked = await controller.undoDeletion()
    XCTAssertFalse(blocked)
    XCTAssertNotNil(controller.errorMessage)
    XCTAssertEqual(controller.deletionHistory, history)
    XCTAssertEqual(try Data(contentsOf: url), bytes)
    _ = try await store.mutate(.renameTag(id: conflict.id, name: "Other"))
    let retried = await controller.undoDeletion()
    XCTAssertTrue(retried)
    XCTAssertEqual(controller.document?.tasks, original.tasks)
    XCTAssertEqual(controller.document?.tags.first, tag)
    XCTAssertEqual(controller.document?.tags.last, TaskTag(id: conflict.id, name: "Other"))
    XCTAssertTrue(controller.deletionHistory.isEmpty)
  }

  func testMixedTaskAndListHistoryBoundsOperationsAndRestoresInLIFOOrder() async throws {
    let url = try storageURL()
    let tags = (0..<11).map { TaskTag(name: "List \($0)") }
    let tasks = tags.enumerated().flatMap { index, tag in
      [
        LocalTask(text: "Todo \(index)"), LocalTask(text: "First", tagIDs: [tag.id]),
        LocalTask(text: "Second", tagIDs: [tag.id]),
      ]
    }
    _ = try seed(LocalTaskDocument(tasks: tasks, tags: tags), at: url)
    let controller = LocalTaskController(store: LocalTaskStore(fileURL: url))
    await controller.refresh()
    for index in tags.indices {
      let taskDeleted = await controller.deleteTask(id: tasks[index * 3].id)
      XCTAssertTrue(taskDeleted)
      let listDeleted = await controller.deleteTag(id: tags[index].id)
      XCTAssertTrue(listDeleted)
    }
    XCTAssertEqual(controller.deletionHistory.count, 20)
    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 20)
    for index in (1..<11).reversed() {
      guard case .tag(let receipt) = try XCTUnwrap(controller.deletionHistory.last) else {
        return XCTFail("Expected list before its earlier task deletion")
      }
      XCTAssertEqual(receipt.tag, tags[index])
      let listRestored = await controller.undoDeletion()
      XCTAssertTrue(listRestored)
      XCTAssertEqual(try taskReceipt(controller.deletionHistory.last).task.id, tasks[index * 3].id)
      let taskRestored = await controller.undoDeletion()
      XCTAssertTrue(taskRestored)
    }
    XCTAssertEqual(controller.document?.tags, Array(tags.dropFirst()))
    XCTAssertEqual(controller.document?.tasks, Array(tasks.dropFirst(3)))
    XCTAssertTrue(controller.deletionHistory.isEmpty)
  }

  func testArchiveCompletedExcludesRepeatingAndUncheckedAndRestoresAllOrNothing() async throws {
    let url = try storageURL()
    let work = TaskTag(name: "Work")
    let open = LocalTask(text: "Open", completed: false, tagIDs: [work.id])
    let doneFirst = LocalTask(text: "Done 1", completed: true, tagIDs: [work.id])
    let dailyDone = LocalTask(
      text: "Daily", completed: true, tagIDs: [work.id], repeatsDaily: true,
      lastCompletedDay: Calendar.current.startOfDay(for: .now))
    let doneSecond = LocalTask(text: "Done 2", completed: true, tagIDs: [work.id])
    let otherDone = LocalTask(text: "Todo done", completed: true)
    let original = LocalTaskDocument(
      tasks: [open, doneFirst, dailyDone, doneSecond, otherDone], tags: [work])
    let store = LocalTaskStore(fileURL: url)
    _ = try seed(original, at: url)

    // Passing all Work IDs still filters to completed && !repeatsDaily on disk.
    let archived = try await store.mutate(
      .archiveCompletedTasks(
        ids: [open.id, doneFirst.id, dailyDone.id, doneSecond.id],
        filter: .tag(work.id), listName: "Work"))
    XCTAssertEqual(archived.document.tasks.map(\.id), [open.id, dailyDone.id, otherDone.id])
    let receipt = try XCTUnwrap(archived.batchDeletionReceipt)
    XCTAssertEqual(receipt.tasks.map(\.task.id), [doneFirst.id, doneSecond.id])

    // No-op archive writes nothing.
    let noWriteStore = LocalTaskStore(fileURL: url, writer: InteractionNoWriteWriter())
    let noOp = try await noWriteStore.mutate(
      .archiveCompletedTasks(
        ids: [open.id, dailyDone.id], filter: .tag(work.id), listName: "Work"))
    XCTAssertNil(noOp.batchDeletionReceipt)
    XCTAssertEqual(noOp.document, archived.document)

    // Conflicting UUID rejects the entire restore without inserting the non-conflicting task.
    var conflictingDoc = archived.document
    var conflict = doneSecond
    conflict.text = "Overwritten"
    conflictingDoc.tasks.append(conflict)
    _ = try seed(conflictingDoc, at: url)
    await assertError(.taskConflict) {
      try await store.mutate(.restoreArchivedTasks(receipt))
    }
    let afterConflict = try await store.load().document
    XCTAssertEqual(afterConflict, conflictingDoc)

    // Exact restore returns both tasks to their original relative positions.
    _ = try seed(archived.document, at: url)
    let restored = try await store.mutate(.restoreArchivedTasks(receipt)).document
    XCTAssertEqual(restored.tasks, original.tasks)

    // If the original tag was deleted before Undo, tasks fall back safely to default Todo.
    let removedTag = try await store.mutate(.deleteTag(work.id)).document
    XCTAssertEqual(removedTag.tags, [])
    let fallback = try await store.mutate(.restoreArchivedTasks(receipt)).document
    let restoredDone = fallback.tasks.filter { $0.id == doneFirst.id || $0.id == doneSecond.id }
    XCTAssertEqual(restoredDone.count, 2)
    XCTAssertTrue(restoredDone.allSatisfy { $0.tagIDs.isEmpty })
  }

  func testArchiveCompletedVerificationFailureRetainsBatchReceiptAndReconciles() async throws {
    let url = try storageURL()
    let work = TaskTag(name: "Work")
    let first = LocalTask(text: "First", completed: true, tagIDs: [work.id])
    let second = LocalTask(text: "Second", completed: true, tagIDs: [work.id])
    let original = LocalTaskDocument(tasks: [first, second], tags: [work])
    _ = try seed(original, at: url)

    let faultStore = InteractionFaultStore(
      fileURL: url, faults: [.trailingWhitespace, .atomic], failReloadAfter: [1])
    let controller = LocalTaskController(store: faultStore)
    await controller.refresh()
    let archived = await controller.archiveCompleted(filter: .tag(work.id))
    XCTAssertFalse(archived)
    XCTAssertTrue(controller.deletionHistory.isEmpty)

    await controller.refresh()
    XCTAssertEqual(controller.deletionHistory.count, 1)
    guard case .archivedTasks(let receipt) = try XCTUnwrap(controller.deletionHistory.last) else {
      return XCTFail("Expected archivedTasks receipt")
    }
    XCTAssertEqual(receipt.tasks.map(\.task.id), [first.id, second.id])
    let undone = await controller.undoDeletion()
    XCTAssertTrue(undone)
    XCTAssertTrue(controller.deletionHistory.isEmpty)
    XCTAssertEqual(controller.document?.tasks, [first, second])
  }
}

private struct InteractionNoWriteWriter: LocalTaskFileWriting {
  func write(_ data: Data, to fileURL: URL) throws { throw LocalTaskStoreError.saveFailed }
}

private struct InteractionTrailingWhitespaceWriter: LocalTaskFileWriting {
  func write(_ data: Data, to fileURL: URL) throws {
    try (data + Data("\n".utf8)).write(to: fileURL, options: .atomic)
  }
}

private struct InteractionBackupFaultWriter: LocalTaskFileWriting {
  enum Mode: CaseIterable { case throwing, noOp, wrongBytes }
  let mode: Mode

  func write(_ data: Data, to fileURL: URL) throws {
    switch mode {
    case .throwing: throw LocalTaskStoreError.saveFailed
    case .noOp: return
    case .wrongBytes: try Data("wrong backup".utf8).write(to: fileURL, options: .atomic)
    }
  }
}

private struct InteractionNormalizationWriter: LocalTaskFileWriting {
  func write(_ data: Data, to fileURL: URL) throws {
    if fileURL.lastPathComponent == "tasks.json" {
      try (data + Data("\n".utf8)).write(to: fileURL, options: .atomic)
    } else {
      try data.write(to: fileURL, options: .atomic)
    }
  }
}

/// Choose a fault at each real storage transaction; keep all file behavior in
/// LocalTaskStore so the regression exercises actual receipts and verification.
private actor InteractionFaultStore: LocalTaskStoring {
  enum Fault: Sendable { case atomic, noWrite, trailingWhitespace }
  let fileURL: URL
  private var faults: [Fault]
  private let failReloadAfter: Set<Int>
  private var mutationCount = 0
  private var failedLoadsRemaining = 0

  init(fileURL: URL, faults: [Fault], failReloadAfter: Set<Int> = []) {
    self.fileURL = fileURL
    self.faults = faults
    self.failReloadAfter = failReloadAfter
  }

  func load() async throws -> LocalTaskSnapshot {
    if failedLoadsRemaining > 0 {
      failedLoadsRemaining -= 1
      throw LocalTaskStoreError.unreadable
    }
    return try await LocalTaskStore(fileURL: fileURL).load()
  }

  func mutate(_ mutation: LocalTaskMutation) async throws -> LocalTaskSnapshot {
    mutationCount += 1
    let fault = faults.isEmpty ? .atomic : faults.removeFirst()
    let writer: any LocalTaskFileWriting
    switch fault {
    case .atomic: writer = AtomicLocalTaskFileWriter()
    case .noWrite: writer = InteractionNoWriteWriter()
    case .trailingWhitespace: writer = InteractionTrailingWhitespaceWriter()
    }
    do {
      return try await LocalTaskStore(fileURL: fileURL, writer: writer).mutate(mutation)
    } catch {
      if failReloadAfter.contains(mutationCount) { failedLoadsRemaining += 1 }
      throw error
    }
  }
}
