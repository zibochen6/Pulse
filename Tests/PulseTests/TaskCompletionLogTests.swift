import Foundation
import XCTest

@testable import Pulse

final class TaskCompletionLogTests: XCTestCase {
  func testMarkdownCreatesDescendingDaysGroupsAndPreservesNotes() {
    let day22 = TaskCompletionLogEntry(
      key: TaskCompletionLogEntryKey.local(taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!),
      day: "2026-12-22", time: "18:00", groupName: "工作", title: "旧任务")
    let day23Work = TaskCompletionLogEntry(
      key: TaskCompletionLogEntryKey.local(taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!),
      day: "2026-12-23", time: "09:15", groupName: "工作", title: "多行\n标题 --> 测试")
    let day23Today = TaskCompletionLogEntry(
      key: TaskCompletionLogEntryKey.today(taskID: String(repeating: "a", count: 64), source: .habit, day: "2026-12-23"),
      day: "2026-12-23", time: "08:30", groupName: "今日待办", title: "阅读")

    let initial = """
      ---
      type: review
      ---

      # 2026-12 待办复盘

      手写月度总结，不能丢。
      """
    var md = TaskCompletionLogMarkdown.upsert(day22, in: initial, month: "2026-12")
    md = TaskCompletionLogMarkdown.upsert(day23Work, in: md, month: "2026-12")
    md = TaskCompletionLogMarkdown.upsert(day23Today, in: md, month: "2026-12")

    XCTAssertTrue(md.contains("type: review"))
    XCTAssertTrue(md.contains("手写月度总结，不能丢。"))
    XCTAssertTrue(md.contains("多行 标题 —> 测试 `09:15`"))
    let idx23 = try! XCTUnwrap(md.range(of: "## 2026-12-23")?.lowerBound)
    let idx22 = try! XCTUnwrap(md.range(of: "## 2026-12-22")?.lowerBound)
    XCTAssertLessThan(idx23, idx22, "Newer dates should appear above older dates")

    // Update title in-place preserves original timestamp.
    let updatedWork = TaskCompletionLogEntry(
      key: day23Work.key, day: "2026-12-23", time: "23:59", groupName: "工作", title: "改名后任务")
    md = TaskCompletionLogMarkdown.upsert(updatedWork, in: md, month: "2026-12")
    XCTAssertTrue(md.contains("- [x] 改名后任务 `09:15` \(TaskCompletionLogMarkdown.marker(for: day23Work.key))"))
    XCTAssertFalse(md.contains("23:59"))

    // Move to a different group prunes empty old group heading.
    let movedWork = TaskCompletionLogEntry(
      key: day23Work.key, day: "2026-12-23", time: "23:59", groupName: "备忘", title: "改名后任务")
    md = TaskCompletionLogMarkdown.upsert(movedWork, in: md, month: "2026-12")
    let day23Range = md.range(of: "## 2026-12-23")!.lowerBound..<md.range(of: "## 2026-12-22")!.lowerBound
    let day23Section = String(md[day23Range])
    XCTAssertFalse(day23Section.contains("### 工作"))
    XCTAssertTrue(day23Section.contains("### 备忘"))
    XCTAssertTrue(day23Section.contains("`09:15`"))

    // Remove both entries under 2026-12-23 prunes the empty day heading while keeping 2026-12-22 and notes.
    md = TaskCompletionLogMarkdown.remove(key: day23Work.key, in: md) ?? md
    XCTAssertTrue(md.contains("## 2026-12-23"))
    XCTAssertFalse(md.contains("### 备忘"))
    md = TaskCompletionLogMarkdown.remove(key: day23Today.key, in: md) ?? md
    XCTAssertFalse(md.contains("## 2026-12-23"))
    XCTAssertTrue(md.contains("## 2026-12-22"))
    XCTAssertTrue(md.contains("手写月度总结，不能丢。"))
    XCTAssertNil(TaskCompletionLogMarkdown.remove(key: "pulse:nonexistent", in: md))
  }

  func testStoreHandlesCrossMonthUncheckAndRejectsSymlinks() async throws {
    let dir = try makeTempDir()
    let indexURL = dir.appendingPathComponent("index.json")
    let logDir = dir.appendingPathComponent("reviews", isDirectory: true)
    let store = TaskCompletionLogStore(indexURL: indexURL)

    let taskID = UUID()
    let key = TaskCompletionLogEntryKey.local(taskID: taskID)
    let decEntry = TaskCompletionLogEntry(
      key: key, day: "2026-12-31", time: "22:10", groupName: "工作", title: "跨年收尾")
    try await store.record(decEntry, in: logDir)

    let decFile = logDir.appendingPathComponent("2026-12.md")
    XCTAssertTrue(try String(contentsOf: decFile).contains("跨年收尾"))

    // Unchecking on 2027-01-01 still removes the 2026-12-31 entry via index.
    try await store.remove(key: key, fallbackDay: "2027-01-01", in: logDir)
    let afterRemove = try String(contentsOf: decFile)
    XCTAssertFalse(afterRemove.contains("跨年收尾"))
    XCTAssertFalse(afterRemove.contains("## 2026-12-31"))

    // Symlink target must be rejected without touching target file.
    let target = dir.appendingPathComponent("unrelated.md")
    try Data("KEEP".utf8).write(to: target)
    let janFile = logDir.appendingPathComponent("2027-01.md")
    try FileManager.default.createSymbolicLink(at: janFile, withDestinationURL: target)
    let janEntry = TaskCompletionLogEntry(
      key: key, day: "2027-01-02", time: "10:00", groupName: "工作", title: "不能写进软链")
    do {
      try await store.record(janEntry, in: logDir)
      XCTFail("Expected symlink rejection")
    } catch {
      XCTAssertEqual(error as? TaskCompletionLogError, .symlinkRejected)
    }
    XCTAssertEqual(try String(contentsOf: target), "KEEP")
  }

  @MainActor
  func testControllerLifecycleForLocalRepeatingDeleteAndTodayReconciliation() async throws {
    let dir = try makeTempDir()
    let suite = "PulseCompletionLog.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let vaultURL = dir.appendingPathComponent("Vault", isDirectory: true)
    let indexURL = dir.appendingPathComponent("index.json")
    let store = TaskCompletionLogStore(indexURL: indexURL)
    let fixedDay = Calendar(identifier: .gregorian).date(
      from: DateComponents(year: 2026, month: 12, day: 23, hour: 10, minute: 30))!
    let logController = TaskCompletionLogController(
      defaults: defaults, store: store, vaultURLProvider: { vaultURL }, now: { fixedDay })
    let logFile = vaultURL.appendingPathComponent("看板/待办复盘/2026-12.md")

    let taskStore = LocalTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
    let tasks = LocalTaskController(store: taskStore)
    tasks.onTaskCompletionChanged = { task, prevDay, group, completed, date in
      logController.handleLocalCompletion(
        task: task, previousLastCompletedDay: prevDay, groupName: group,
        completed: completed, at: date)
    }
    tasks.onTaskUpdated = { task, group in
      logController.handleLocalTaskUpdated(task: task, groupName: group)
    }
    tasks.onTagRenamed = { id, name, list in
      logController.handleLocalTagRenamed(tagID: id, newName: name, tasks: list)
    }
    await tasks.refresh()
    let workID = UUID()
    let createdTag = await tasks.createTag(id: workID, name: "工作")
    XCTAssertTrue(createdTag)
    let savedTask = await tasks.saveTask(id: nil, text: "写周报", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(savedTask)
    let task = try XCTUnwrap(tasks.document?.tasks.first)

    // Check -> logged.
    await tasks.setCompleted(true, taskID: task.id)?.value
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("写周报"))

    // Edit completed task title -> updated in log.
    let editedTask = await tasks.saveTask(
      id: task.id, text: "写 Q4 周报", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(editedTask)
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("写 Q4 周报"))
    XCTAssertFalse(try String(contentsOf: logFile).contains("- [x] 写周报 "))

    // Rename tag -> group heading updated in log.
    let renamed = await tasks.renameTag(id: workID, name: "研发")
    XCTAssertTrue(renamed)
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("### 研发"))

    // Delete completed task -> history PRESERVED!
    let deleted = await tasks.deleteTask(id: task.id)
    XCTAssertTrue(deleted)
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("写 Q4 周报"))

    // Undo deletion then uncheck -> entry automatically removed!
    let undone = await tasks.undoDeletion()
    XCTAssertTrue(undone)
    await tasks.setCompleted(false, taskID: task.id)?.value
    await logController.waitForIdle()
    XCTAssertFalse(try String(contentsOf: logFile).contains("写 Q4 周报"))

    // Daily repeating task: Day 1 completion logged; reset preserves history.
    let savedRepeat = await tasks.saveTask(
      id: nil, text: "晨跑", tagIDs: [workID], newTagNames: [], repeatsDaily: true)
    XCTAssertTrue(savedRepeat)
    let repeatTask = try XCTUnwrap(tasks.document?.tasks.first { $0.text == "晨跑" })
    await tasks.setCompleted(true, taskID: repeatTask.id)?.value
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("晨跑"))
    await tasks.resetRepeatingTasks()
    await logController.waitForIdle()
    XCTAssertTrue(try String(contentsOf: logFile).contains("晨跑"))

    // Today snapshot reconciliation: check adds, uncheck removes, disappearing task keeps history.
    let habitTask = TodayBridgeTask(
      id: String(repeating: "b", count: 64), title: "阅读", completed: true, source: .habit)
    let quickTask = TodayBridgeTask(
      id: String(repeating: "c", count: 64), title: "寄快递", completed: true, source: .quick)
    logController.handleTodayConnectedSnapshot(day: "2026-12-23", tasks: [habitTask, quickTask])
    await logController.waitForIdle()
    let afterSnapshot = try String(contentsOf: logFile)
    XCTAssertTrue(afterSnapshot.contains("阅读"))
    XCTAssertTrue(afterSnapshot.contains("寄快递"))

    var uncheckedHabit = habitTask
    uncheckedHabit.completed = false
    // quickTask omitted (simulates deleted in Obsidian) -> must stay in review log!
    logController.handleTodayConnectedSnapshot(day: "2026-12-23", tasks: [uncheckedHabit])
    await logController.waitForIdle()
    let afterReconcile = try String(contentsOf: logFile)
    XCTAssertFalse(afterReconcile.contains("阅读"))
    XCTAssertTrue(afterReconcile.contains("寄快递"))

    // Pending write guard in PulseExitPolicy.
    XCTAssertFalse(PulseExitPolicy(
      popoverOpen: false, settingsOpen: false, hasUnsavedEdits: false,
      hasPendingWrites: true).canInstallAutomatically)
  }

  @MainActor
  func testEnsureLoggedBackfillsMissingPreservesExistingAndGuardsDisabledOrUnconfigured()
    async throws
  {
    let dir = try makeTempDir()
    let suite = "PulseCompletionLogArchive.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let vaultURL = dir.appendingPathComponent("Vault", isDirectory: true)
    let indexURL = dir.appendingPathComponent("index.json")
    let store = TaskCompletionLogStore(indexURL: indexURL)
    let logController = TaskCompletionLogController(
      defaults: defaults, store: store, vaultURLProvider: { vaultURL })
    let logDir = vaultURL.appendingPathComponent("看板/待办复盘", isDirectory: true)
    let novFile = logDir.appendingPathComponent("2026-11.md")
    let decFile = logDir.appendingPathComponent("2026-12.md")

    let existingTask = LocalTask(text: "已记录旧任务", completed: true)
    let missingTask = LocalTask(text: "补齐的完成任务", completed: true)
    let novEntry = TaskCompletionLogEntry(
      key: TaskCompletionLogEntryKey.local(taskID: existingTask.id),
      day: "2026-11-28", time: "09:15", groupName: "工作", title: existingTask.text)
    try await store.record(novEntry, in: logDir)

    let decDate = Calendar(identifier: .gregorian).date(
      from: DateComponents(year: 2026, month: 12, day: 28, hour: 11, minute: 20))!
    try await logController.ensureBatchLogged([
      (task: existingTask, groupName: "新组名", completedAt: decDate),
      (task: missingTask, groupName: "工作", completedAt: decDate),
    ])

    let novText = try String(contentsOf: novFile)
    let decText = try String(contentsOf: decFile)
    XCTAssertTrue(novText.contains("- [x] 已记录旧任务 `09:15`"))
    XCTAssertFalse(decText.contains("已记录旧任务"))
    XCTAssertTrue(decText.contains("- [x] 补齐的完成任务 `11:20`"))
    XCTAssertTrue(decText.contains("### 工作"))

    // Symlink target must be rejected before writing and must leave index untouched.
    let target = dir.appendingPathComponent("unrelated.md")
    try Data("KEEP".utf8).write(to: target)
    let janFile = logDir.appendingPathComponent("2027-01.md")
    try FileManager.default.createSymbolicLink(at: janFile, withDestinationURL: target)
    let janTask = LocalTask(text: "软链测试", completed: true)
    let janDate = Calendar(identifier: .gregorian).date(
      from: DateComponents(year: 2027, month: 1, day: 2, hour: 10, minute: 0))!
    do {
      try await logController.ensureBatchLogged([
        (task: janTask, groupName: "工作", completedAt: janDate)
      ])
      XCTFail("Expected symlink rejection")
    } catch {
      XCTAssertEqual(error as? TaskCompletionLogError, .symlinkRejected)
    }
    XCTAssertEqual(try String(contentsOf: target), "KEEP")

    // Disabled toggle and missing folder must fail closed rather than silently succeeding.
    logController.setEnabled(false)
    do {
      try await logController.ensureBatchLogged([
        (task: missingTask, groupName: "工作", completedAt: decDate)
      ])
      XCTFail("Expected loggingDisabled")
    } catch {
      XCTAssertEqual(error as? TaskCompletionLogError, .loggingDisabled)
    }

    let unconfiguredSuite = "PulseCompletionLogUnconfigured.\(UUID())"
    let unconfiguredDefaults = try XCTUnwrap(UserDefaults(suiteName: unconfiguredSuite))
    defer { unconfiguredDefaults.removePersistentDomain(forName: unconfiguredSuite) }
    let unconfigured = TaskCompletionLogController(
      defaults: unconfiguredDefaults, store: store, vaultURLProvider: { nil })
    do {
      try await unconfigured.ensureBatchLogged([
        (task: missingTask, groupName: "工作", completedAt: decDate)
      ])
      XCTFail("Expected folderNotConfigured")
    } catch {
      XCTAssertEqual(error as? TaskCompletionLogError, .folderNotConfigured)
    }
  }

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PulseCompletionLogTests-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }
}
