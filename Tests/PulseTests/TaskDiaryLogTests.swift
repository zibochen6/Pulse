import Foundation
import XCTest

@testable import Pulse

final class TaskDiaryLogTests: XCTestCase {
  func testPathTemplateValidationAndResolution() {
    let monthly = try? XCTUnwrap(TaskDiaryLogPathTemplate(validating: " Daily/{YYYY}/{YYYY-MM}.md "))
    XCTAssertNotNil(monthly)
    XCTAssertEqual(monthly?.raw, "Daily/{YYYY}/{YYYY-MM}.md")
    XCTAssertFalse(monthly?.isDailySingleFile ?? true)
    XCTAssertEqual(monthly?.relativePath(forDay: "2026-12-29"), "Daily/2026/2026-12.md")

    let daily = try? XCTUnwrap(TaskDiaryLogPathTemplate(validating: "Daily/{YYYY}-{MM}-{DD}.md"))
    XCTAssertTrue(daily?.isDailySingleFile ?? false)
    XCTAssertEqual(daily?.relativePath(forDay: "2026-12-29"), "Daily/2026-12-29.md")

    // Reject unsafe or non-date-scoped templates.
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized(""))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("/Daily/{YYYY}/{YYYY-MM}.md"))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("../Daily/{YYYY-MM}.md"))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("Daily/{YYYY-MM}.txt"))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("Daily/static.md"))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("Daily/{UNKNOWN}.md"))
    XCTAssertNil(TaskDiaryLogPathTemplate.normalized("Daily\\{YYYY-MM}.md"))
  }

  func testMarkdownWritesAscendingCheckmarkStrikethroughAndPreservesDiaryByteForByte() {
    let key1 = TaskCompletionLogEntryKey.local(
      taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!)
    let key2 = TaskCompletionLogEntryKey.local(
      taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!)
    let key3 = TaskCompletionLogEntryKey.today(
      taskID: String(repeating: "a", count: 64), source: .habit, day: "2026-12-28")

    // Empty file creates monthly heading + date heading + item directly (no tag/subheading).
    let fresh = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: key1, day: "2026-12-29", time: "09:10", title: "完成周报"),
      in: nil)
    XCTAssertEqual(
      fresh,
      """
      # 2026-12

      ## 2026-12-29

      - ✅ ~~完成周报~~ `09:10` \(TaskDiaryLogMarkdown.marker(for: key1))

      """)

    // Existing diary with frontmatter, 3 blank lines in prose, and weekday heading.
    let initial = """
      ---
      type: diary
      ---

      # 2026-12

      ## 2026-12-24

      平安夜记录。



      保留三个空行。

      ## 2026-12-28 星期一

      今天写了点总结。
      """
    var md = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: key3, day: "2026-12-28", time: "08:30", title: "阅读 ~~30m~~\n--> ok"),
      in: initial)
    XCTAssertTrue(md.contains("平安夜记录。\n\n\n\n保留三个空行。"))
    XCTAssertTrue(
      md.contains(
        "今天写了点总结。\n\n- ✅ ~~阅读 ∼∼30m∼∼ —> ok~~ `08:30` \(TaskDiaryLogMarkdown.marker(for: key3))"))
    XCTAssertFalse(md.contains("### "))

    // Second item on same day sits right below the first (no blank line between tasks).
    md = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: key2, day: "2026-12-28", time: "14:20", title: "写文档"),
      in: md)
    XCTAssertTrue(
      md.contains(
        "- ✅ ~~阅读 ∼∼30m∼∼ —> ok~~ `08:30` \(TaskDiaryLogMarkdown.marker(for: key3))\n- ✅ ~~写文档~~ `14:20` \(TaskDiaryLogMarkdown.marker(for: key2))"))

    // Editing title in place keeps original HH:mm timestamp.
    md = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: key2, day: "2026-12-28", time: "23:59", title: "写完整文档"),
      in: md)
    XCTAssertTrue(
      md.contains("- ✅ ~~写完整文档~~ `14:20` \(TaskDiaryLogMarkdown.marker(for: key2))"))
    XCTAssertFalse(md.contains("23:59"))

    // Earlier date inserts in ascending order before 2026-12-28.
    let keyMid = TaskCompletionLogEntryKey.local(
      taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!)
    md = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: keyMid, day: "2026-12-26", time: "11:00", title: "补记"),
      in: md)
    let idx24 = try! XCTUnwrap(md.range(of: "## 2026-12-24")?.lowerBound)
    let idx26 = try! XCTUnwrap(md.range(of: "## 2026-12-26")?.lowerBound)
    let idx28 = try! XCTUnwrap(md.range(of: "## 2026-12-28")?.lowerBound)
    XCTAssertLessThan(idx24, idx26)
    XCTAssertLessThan(idx26, idx28)

    // Unchecking the sole entry under 2026-12-26 prunes the empty heading.
    md = TaskDiaryLogMarkdown.remove(key: keyMid, in: md) ?? md
    XCTAssertFalse(md.contains("## 2026-12-26"))
    XCTAssertTrue(md.contains("平安夜记录。\n\n\n\n保留三个空行。"))

    // Unchecking entries under 2026-12-28 preserves the heading and user prose.
    md = TaskDiaryLogMarkdown.remove(key: key3, in: md) ?? md
    md = TaskDiaryLogMarkdown.remove(key: key2, in: md) ?? md
    XCTAssertTrue(md.contains("## 2026-12-28 星期一"))
    XCTAssertTrue(md.contains("今天写了点总结。"))
    XCTAssertFalse(md.contains("pulse-diary:"))
    XCTAssertNil(TaskDiaryLogMarkdown.remove(key: "local:missing", in: md))
  }

  func testMarkdownPreservesCRLF() {
    let key = TaskCompletionLogEntryKey.local(
      taskID: UUID(uuidString: "00000000-0000-0000-0000-000000000009")!)
    let crlf = "# 2026-12\r\n\r\n## 2026-12-29\r\n\r\n手写内容。\r\n"
    let updated = TaskDiaryLogMarkdown.upsert(
      TaskDiaryLogEntry(key: key, day: "2026-12-29", time: "10:00", title: "测试CRLF"),
      in: crlf)
    XCTAssertTrue(updated.contains("\r\n\r\n- ✅ ~~测试CRLF~~ `10:00`"))
    XCTAssertFalse(updated.replacingOccurrences(of: "\r\n", with: "").contains("\n"))
  }

  func testStoreRejectsFileAndDirectorySymlinksAndHandlesCrossMonthUncheck() async throws {
    let dir = try makeTempDir()
    let vault = dir.appendingPathComponent("Vault", isDirectory: true)
    let indexURL = dir.appendingPathComponent("diary-index.json")
    let store = TaskDiaryLogStore(indexURL: indexURL)
    let template = TaskDiaryLogPathTemplate.default

    let taskID = UUID()
    let key = TaskCompletionLogEntryKey.local(taskID: taskID)
    try await store.record(
      TaskDiaryLogEntry(key: key, day: "2026-12-31", time: "22:15", title: "跨年收尾"),
      in: vault, pathTemplate: template)
    let decFile = vault.appendingPathComponent("Daily/2026/2026-12.md")
    XCTAssertTrue(try String(contentsOf: decFile).contains("- ✅ ~~跨年收尾~~ `22:15`"))

    // Uncheck on 2027-01-01 still removes the 2026-12-31 entry via index.
    try await store.remove(key: key, fallbackDay: "2027-01-01", in: vault, pathTemplate: template)
    let afterRemove = try String(contentsOf: decFile)
    XCTAssertFalse(afterRemove.contains("跨年收尾"))
    XCTAssertFalse(afterRemove.contains("## 2026-12-31"))

    // Intermediate directory symlink under vault must be rejected.
    let outside = dir.appendingPathComponent("Outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    let symlinkYear = vault.appendingPathComponent("Daily/2027", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: symlinkYear, withDestinationURL: outside)
    do {
      try await store.record(
        TaskDiaryLogEntry(key: key, day: "2027-01-02", time: "10:00", title: "禁止写入"),
        in: vault, pathTemplate: template)
      XCTFail("Expected symlink rejection")
    } catch {
      XCTAssertEqual(error as? TaskDiaryLogError, .symlinkRejected)
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: outside.appendingPathComponent("2027-01.md").path))

    // File symlink must also be rejected without modifying target file.
    let target = dir.appendingPathComponent("keep.md")
    try Data("KEEP".utf8).write(to: target)
    let janFile = vault.appendingPathComponent("Daily/2026/2026-11.md")
    try FileManager.default.createSymbolicLink(at: janFile, withDestinationURL: target)
    do {
      try await store.record(
        TaskDiaryLogEntry(key: key, day: "2026-11-05", time: "09:00", title: "禁止软链文件"),
        in: vault, pathTemplate: template)
      XCTFail("Expected symlink rejection")
    } catch {
      XCTAssertEqual(error as? TaskDiaryLogError, .symlinkRejected)
    }
    XCTAssertEqual(try String(contentsOf: target), "KEEP")
  }

  @MainActor
  func testControllerLifecycleForAllSourcesArchiveAndSnapshotIdempotence() async throws {
    let dir = try makeTempDir()
    let suite = "PulseDiaryLog.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }

    let vaultURL = dir.appendingPathComponent("Vault", isDirectory: true)
    let indexURL = dir.appendingPathComponent("diary-index.json")
    let store = TaskDiaryLogStore(indexURL: indexURL)
    let fixedDay = Calendar(identifier: .gregorian).date(
      from: DateComponents(year: 2026, month: 12, day: 29, hour: 10, minute: 30))!
    let diary = TaskDiaryLogController(
      defaults: defaults, store: store, vaultURLProvider: { vaultURL }, now: { fixedDay })
    let diaryFile = vaultURL.appendingPathComponent("Daily/2026/2026-12.md")

    let taskStore = LocalTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
    let tasks = LocalTaskController(store: taskStore)
    tasks.onTaskCompletionChanged = { task, prevDay, _, completed, date in
      diary.handleLocalCompletion(
        task: task, previousLastCompletedDay: prevDay, completed: completed, at: date)
    }
    tasks.onTaskUpdated = { task, _ in diary.handleLocalTaskUpdated(task: task) }
    tasks.onArchiveTasks = { items in try await diary.ensureBatchLogged(items) }
    await tasks.refresh()

    let workID = UUID()
    let createdTag = await tasks.createTag(id: workID, name: "工作")
    XCTAssertTrue(createdTag)
    let savedTask = await tasks.saveTask(id: nil, text: "写周报", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(savedTask)
    let task = try XCTUnwrap(tasks.document?.tasks.first)

    // Complete -> written directly with checkmark & strikethrough, no tag label.
    await tasks.setCompleted(true, taskID: task.id)?.value
    await diary.waitForIdle()
    let afterCheck = try String(contentsOf: diaryFile)
    XCTAssertTrue(afterCheck.contains("- ✅ ~~写周报~~ `"))
    XCTAssertFalse(afterCheck.contains("### 工作"))

    // Edit title -> updated in place.
    let editedTask = await tasks.saveTask(
      id: task.id, text: "写 Q4 周报", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(editedTask)
    await diary.waitForIdle()
    XCTAssertTrue(try String(contentsOf: diaryFile).contains("- ✅ ~~写 Q4 周报~~ `"))
    XCTAssertFalse(try String(contentsOf: diaryFile).contains("~~写周报~~"))

    // Delete completed task -> history preserved in diary.
    let deleted = await tasks.deleteTask(id: task.id)
    XCTAssertTrue(deleted)
    await diary.waitForIdle()
    XCTAssertTrue(try String(contentsOf: diaryFile).contains("- ✅ ~~写 Q4 周报~~ `"))

    // Undo deletion then uncheck -> removed from diary.
    let undone = await tasks.undoDeletion()
    XCTAssertTrue(undone)
    await tasks.setCompleted(false, taskID: task.id)?.value
    await diary.waitForIdle()
    XCTAssertFalse(try String(contentsOf: diaryFile).contains("写 Q4 周报"))

    // Daily repeating task: completion written; next-day reset keeps history.
    let savedRepeat = await tasks.saveTask(
      id: nil, text: "晨跑", tagIDs: [workID], newTagNames: [], repeatsDaily: true)
    XCTAssertTrue(savedRepeat)
    let repeatTask = try XCTUnwrap(tasks.document?.tasks.first { $0.text == "晨跑" })
    await tasks.setCompleted(true, taskID: repeatTask.id)?.value
    await diary.waitForIdle()
    XCTAssertTrue(try String(contentsOf: diaryFile).contains("- ✅ ~~晨跑~~ `"))
    await tasks.resetRepeatingTasks()
    await diary.waitForIdle()
    XCTAssertTrue(try String(contentsOf: diaryFile).contains("- ✅ ~~晨跑~~ `"))

    // Today snapshot reconciliation: check adds, repeated snapshot is a no-op, uncheck removes, disappearing keeps history.
    let habit = TodayBridgeTask(
      id: String(repeating: "b", count: 64), title: "阅读", completed: true, source: .habit)
    let quick = TodayBridgeTask(
      id: String(repeating: "c", count: 64), title: "寄快递", completed: true, source: .quick)
    diary.handleTodayConnectedSnapshot(day: "2026-12-29", tasks: [habit, quick])
    await diary.waitForIdle()
    let afterSnapshot = try String(contentsOf: diaryFile)
    XCTAssertTrue(afterSnapshot.contains("- ✅ ~~阅读~~ `10:30`"))
    XCTAssertTrue(afterSnapshot.contains("- ✅ ~~寄快递~~ `10:30`"))

    let attrsBefore = try FileManager.default.attributesOfItem(atPath: diaryFile.path)
    let mtimeBefore = attrsBefore[.modificationDate] as? Date
    try await Task.sleep(for: .milliseconds(20))
    diary.handleTodayConnectedSnapshot(day: "2026-12-29", tasks: [habit, quick])
    await diary.waitForIdle()
    let attrsAfter = try FileManager.default.attributesOfItem(atPath: diaryFile.path)
    XCTAssertEqual(attrsAfter[.modificationDate] as? Date, mtimeBefore)

    var uncheckedHabit = habit
    uncheckedHabit.completed = false
    diary.handleTodayConnectedSnapshot(day: "2026-12-29", tasks: [uncheckedHabit])
    await diary.waitForIdle()
    let afterReconcile = try String(contentsOf: diaryFile)
    XCTAssertFalse(afterReconcile.contains("阅读"))
    XCTAssertTrue(afterReconcile.contains("寄快递"))

    // Archive fails closed when disabled or vault missing.
    diary.setEnabled(false)
    do {
      try await diary.ensureBatchLogged([(task: task, groupName: "工作", completedAt: fixedDay)])
      XCTFail("Expected loggingDisabled")
    } catch {
      XCTAssertEqual(error as? TaskDiaryLogError, .loggingDisabled)
    }

    let unconfiguredSuite = "PulseDiaryLogNoVault.\(UUID())"
    let unconfiguredDefaults = try XCTUnwrap(UserDefaults(suiteName: unconfiguredSuite))
    defer { unconfiguredDefaults.removePersistentDomain(forName: unconfiguredSuite) }
    let unconfigured = TaskDiaryLogController(
      defaults: unconfiguredDefaults, store: store, vaultURLProvider: { nil })
    do {
      try await unconfigured.ensureBatchLogged([
        (task: task, groupName: "工作", completedAt: fixedDay)
      ])
      XCTFail("Expected vaultNotConfigured")
    } catch {
      XCTAssertEqual(error as? TaskDiaryLogError, .vaultNotConfigured)
    }

    // Pending write guard in PulseExitPolicy.
    XCTAssertFalse(
      PulseExitPolicy(
        popoverOpen: false, settingsOpen: false, hasUnsavedEdits: false,
        hasPendingWrites: true
      ).canInstallAutomatically)
  }

  private func makeTempDir() throws -> URL {
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("PulseDiaryLogTests-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
    return dir
  }
}
