import AppKit
import Combine
import SwiftUI
import XCTest
import os

@testable import Pulse

@MainActor
final class TodayTaskBridgeTests: XCTestCase {
  func testPairingCanonicalizesTheVaultAndPausesOnlyThePreviousChannel() async throws {
    let fixture = try fixture()
    let vault = try fixture.makeVault("first/Personal")
    let alias = fixture.directory.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: vault)
    let storage = fixture.storage()
    let paired = try await storage.connect(to: vault, replacing: nil)
    let viaAlias = try await storage.connect(to: alias, replacing: paired)
    XCTAssertEqual(viaAlias, paired)
    let original = try await storage.enqueue(.init(kind: .add, title: "First"), for: paired)
    XCTAssertEqual(original.tasks.map(\.title), ["First"])

    let other = try await storage.connect(
      to: fixture.makeVault("second/Personal"), replacing: paired)
    XCTAssertNotEqual(other.id, paired.id)
    XCTAssertFalse(try fixture.client(paired).enabled)
    XCTAssertTrue(try fixture.client(other).enabled)
    XCTAssertEqual(try fixture.client(other).operations.count, 0)

    _ = try await storage.connect(to: vault, replacing: other)
    XCTAssertFalse(try fixture.client(other).enabled)
    XCTAssertEqual(try fixture.client(paired).operations.map(\.title), ["First"])
    let mode =
      try FileManager.default.attributesOfItem(atPath: fixture.channel(paired).path)[
        .posixPermissions] as? Int
    XCTAssertEqual(mode, 0o700)
  }

  func testOfflineQueueSurvivesRestartAndClearsOnlyAfterAValidSnapshotAndReceipt() async throws {
    let fixture = try fixture()
    let storage = fixture.storage()
    let vault = try await storage.connect(to: fixture.makeVault("Personal"), replacing: nil)
    try fixture.publish(vault, tasks: [fixture.quick, fixture.project])
    let initial = try await storage.refresh(vault)
    XCTAssertEqual(initial.connection, .connected)
    XCTAssertEqual(initial.tasks.map(\.id), [fixture.quick.id, fixture.project.id])
    try FileManager.default.removeItem(
      at: fixture.channel(vault).appendingPathComponent("board.json"))

    let reopened = fixture.storage()
    let offline = try await reopened.refresh(vault)
    XCTAssertEqual(offline.connection, .waiting)
    XCTAssertEqual(offline.tasks.count, 2)
    var order = TodayTaskOrder()
    let visit = TodayTaskOrder.Scope(vault: vault.url, day: offline.day, visit: UUID())
    XCTAssertEqual(order.update(offline.tasks, in: visit), offline.tasks)
    let finish = TodayBridgeOperation.targeting(
      offline.tasks[0], day: fixture.day, kind: .complete, completed: true)
    let remove = TodayBridgeOperation.targeting(offline.tasks[1], day: fixture.day, kind: .delete)
    let first = TodayBridgeOperation(kind: .add, title: "同名任务")
    let second = TodayBridgeOperation(kind: .add, title: "同名任务")
    for operation in [finish, remove, first, second] {
      _ = try await reopened.enqueue(operation, for: vault)
    }
    let queued = try await fixture.storage().refresh(vault)
    XCTAssertEqual(queued.operations.map(\.id), [finish.id, remove.id, first.id, second.id])
    XCTAssertEqual(queued.tasks.map(\.id), [first.id, second.id, fixture.quick.id])
    XCTAssertEqual(queued.tasks.map(\.isPending), [true, true, true])
    XCTAssertTrue(try XCTUnwrap(queued.tasks.last).completed)
    let shown = order.update(queued.tasks, in: visit)
    XCTAssertEqual(shown.map(\.id), [fixture.quick.id, first.id, second.id])
    XCTAssertTrue(try XCTUnwrap(shown.first).completed)

    let receipts = [finish, remove, first, second].map {
      TodayBridgeReceipt(id: $0.id, code: .applied)
    }
    try fixture.publish(
      vault, tasks: [fixture.quick, fixture.project], issue: .sourceUnavailable, receipts: receipts)
    let unavailable = try await storage.refresh(vault)
    XCTAssertEqual(unavailable.connection, .sourceUnavailable)
    XCTAssertEqual(unavailable.operations.count, 4)
    XCTAssertEqual(order.update(unavailable.tasks, in: visit), shown)

    let done = TodayBridgeRecordedTask(
      id: fixture.quick.id, title: fixture.quick.title, completed: true, source: .quick)
    let newRows = ["a", "b"].map {
      TodayBridgeRecordedTask(
        id: String(repeating: $0, count: 64), title: "同名任务", completed: false, source: .quick)
    }
    try fixture.publish(vault, tasks: [done] + newRows, receipts: receipts)
    let synced = try await storage.refresh(vault)
    XCTAssertEqual(synced.connection, .connected)
    XCTAssertTrue(synced.operations.isEmpty)
    XCTAssertEqual(synced.tasks.map(\.id), newRows.map(\.id) + [done.id])
    XCTAssertEqual(synced.tasks.filter(\.isPending).count, 0)
    XCTAssertEqual(order.update(synced.tasks, in: visit), [done.row] + newRows.map(\.row))
  }

  func testVisitKeepsLatestValuesAndForgetsRemovedIDsAcrossRefreshes() throws {
    let fixture = try fixture()
    let scope = TodayTaskOrder.Scope(vault: fixture.root, day: fixture.day, visit: UUID())
    var order = TodayTaskOrder()
    let a = fixture.quick.row
    let b = fixture.project.row
    let renamed = TodayBridgeTask(id: a.id, title: b.title, completed: true, source: .quick)
    XCTAssertEqual(order.update([a, b], in: scope), [a, b])
    XCTAssertEqual(order.update([b, renamed], in: scope), [renamed, b])
    XCTAssertEqual(order.update([b], in: scope), [b])
    XCTAssertEqual(order.update([a, b], in: scope), [b, a])
    let other = TodayTaskOrder.Scope(vault: fixture.directory, day: scope.day, visit: scope.visit)
    XCTAssertEqual(order.update([a, b], in: other), [a, b])
    let waiting = TodayTaskOrder.Scope(vault: other.vault, day: nil, visit: other.visit)
    let queued = TodayBridgeTask(
      id: "new", title: a.title, completed: false, source: .quick, isPending: true)
    XCTAssertEqual(order.update([queued], in: waiting), [queued])
    XCTAssertEqual(order.update([], in: waiting), [])
    XCTAssertEqual(order.update([b, a], in: scope), [b, a])
  }

  func testNewDayPublishesEvenWhenTheBoardAndConnectionAreUnchanged() async throws {
    let fixture = try fixture()
    let name = "PulseTodayDate.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let clock = OSAllocatedUnfairLock(initialState: fixture.now)
    let bridge = TodayTaskBridge(
      defaults: defaults, bridgeRoot: fixture.root, now: { clock.withLock { $0 } })
    try await bridge.connect(to: fixture.makeVault("Today"))
    bridge.stop()
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let rows = [fixture.project, fixture.quick]
    try fixture.publish(vault, tasks: rows)
    await bridge.refresh()
    let presentation = TodayTaskPresentation()
    presentation.beginPopoverVisit()
    func scope() -> TodayTaskOrder.Scope {
      .init(vault: vault.url, day: bridge.currentDay, visit: presentation.popoverVisit)
    }
    var order = TodayTaskOrder()
    let before = bridge.tasks
    let previous = Array(before.reversed())
    XCTAssertEqual(order.update(previous, in: scope()), previous)
    XCTAssertEqual(order.update(before, in: scope()), previous)

    var days: [String?] = []
    let observer = bridge.$currentDay.sink { days.append($0) }
    defer { observer.cancel() }
    let tomorrow = fixture.now.addingTimeInterval(86_400)
    clock.withLock { $0 = tomorrow }
    try fixture.publish(vault, tasks: rows, at: tomorrow)
    await bridge.refresh()
    await bridge.refresh()
    XCTAssertEqual(bridge.tasks, before)
    XCTAssertEqual(bridge.connection, .connected)
    XCTAssertEqual(days, [fixture.day, TodayBridgeStorage.dayKey(for: tomorrow)])
    XCTAssertEqual(order.update(bridge.tasks, in: scope()), before)
  }

  func testFailuresPersistAndRetryUsesTheCurrentCheckboxWithANewOperationID() async throws {
    let fixture = try fixture()
    let storage = fixture.storage()
    let vault = try await storage.connect(to: fixture.makeVault("Personal"), replacing: nil)
    try fixture.publish(vault, tasks: [fixture.quick])
    let initial = try await storage.refresh(vault)
    let operation = TodayBridgeOperation.targeting(
      initial.tasks[0], day: fixture.day, kind: .delete)
    _ = try await storage.enqueue(operation, for: vault)
    let checked = TodayBridgeRecordedTask(
      id: fixture.quick.id, title: fixture.quick.title, completed: true, source: .quick)
    try fixture.publish(
      vault, tasks: [checked], receipts: [.init(id: operation.id, code: .conflict)])
    let reopened = fixture.storage()
    let failed = try await reopened.refresh(vault)
    XCTAssertTrue(failed.operations.isEmpty)
    XCTAssertEqual(failed.tasks.map(\.completed), [true])
    XCTAssertEqual(failed.failures.map(\.code), [.conflict])
    XCTAssertTrue(try XCTUnwrap(failed.failures.first).canRetry)

    try fixture.publish(vault, tasks: [checked], issue: .sourceUnavailable)
    let temporarilyUnavailable = try await reopened.resolveFailure(
      operation.id, retry: true, for: vault)
    XCTAssertTrue(temporarilyUnavailable.operations.isEmpty)
    XCTAssertEqual(temporarilyUnavailable.failures.map(\.id), [operation.id])
    XCTAssertEqual(temporarilyUnavailable.failures.map(\.canRetry), [false])

    try fixture.publish(vault, tasks: [checked])
    let retried = try await reopened.resolveFailure(operation.id, retry: true, for: vault)
    let next = try XCTUnwrap(retried.operations.first)
    XCTAssertNotEqual(next.id, operation.id)
    XCTAssertEqual(next.taskID, operation.taskID)
    XCTAssertEqual(next.expectedCompleted, true)
    XCTAssertTrue(retried.failures.isEmpty)
    try fixture.publish(
      vault, tasks: [checked], receipts: [.init(id: next.id, code: .unsafeDelete)])
    let rejected = try await reopened.refresh(vault)
    XCTAssertEqual(rejected.failures.map(\.canRetry), [false])
    let dismissed = try await reopened.resolveFailure(next.id, retry: false, for: vault)
    XCTAssertTrue(dismissed.failures.isEmpty)
    XCTAssertTrue(try fixture.client(vault).operations.isEmpty)
  }

  func testChangedTaskAndIncompatibleBoardDoNotDestroyLastReadableSnapshot() async throws {
    let fixture = try fixture()
    let storage = fixture.storage()
    let vault = try await storage.connect(to: fixture.makeVault("Personal"), replacing: nil)
    try fixture.publish(vault, tasks: [fixture.quick])
    let initial = try await storage.refresh(vault)
    let delete = TodayBridgeOperation.targeting(
      initial.tasks[0], day: fixture.day, kind: .delete)
    let renamed = TodayBridgeRecordedTask(
      id: fixture.quick.id, title: "Renamed", completed: false, source: .quick)
    try fixture.publish(vault, tasks: [renamed])
    do {
      _ = try await storage.enqueue(delete, for: vault)
      XCTFail("A stale title should not delete a renamed task")
    } catch {
      XCTAssertEqual(error as? TodayBridgeError, .taskChanged)
    }
    _ = try await storage.refresh(vault)
    try fixture.publish(vault, tasks: [], version: 2)
    let state = try await fixture.storage().refresh(vault)
    XCTAssertEqual(state.connection, .protocolMismatch)
    XCTAssertEqual(state.tasks.map(\.title), ["Renamed"])
    XCTAssertTrue(state.operations.isEmpty)
    let clientFile = fixture.channel(vault).appendingPathComponent("client.json")
    let boardFile = fixture.channel(vault).appendingPathComponent("board.json")
    let clientData = try Data(contentsOf: clientFile)
    let boardData = try Data(contentsOf: boardFile)
    do {
      _ = try await storage.enqueue(.init(kind: .add, title: "New"), for: vault)
      XCTFail("A version mismatch should not accept new mutations")
    } catch {
      XCTAssertEqual(error as? TodayBridgeError, .protocolMismatch)
    }
    XCTAssertEqual(try Data(contentsOf: clientFile), clientData)
    XCTAssertEqual(try Data(contentsOf: boardFile), boardData)
  }

  func testANewDayHidesYesterdaysRowsButKeepsPendingOperations() async throws {
    let fixture = try fixture()
    let storage = fixture.storage()
    let vault = try await storage.connect(to: fixture.makeVault("Personal"), replacing: nil)
    try fixture.publish(vault, tasks: [fixture.quick])
    let initial = try await storage.refresh(vault)
    let toggle = TodayBridgeOperation.targeting(
      initial.tasks[0], day: fixture.day, kind: .complete, completed: true)
    _ = try await storage.enqueue(toggle, for: vault)
    let newTask = TodayBridgeOperation(kind: .add, title: "Carry into today")
    _ = try await storage.enqueue(newTask, for: vault)

    let nextDay = fixture.storage(now: fixture.now.addingTimeInterval(86400))
    let state = try await nextDay.refresh(vault)
    XCTAssertEqual(state.connection, .waiting)
    XCTAssertEqual(state.tasks.map(\.id), [newTask.id])
    XCTAssertEqual(state.operations.map(\.id), [toggle.id, newTask.id])
  }

  func testSyncRejectsSymlinkClientAndLeavesItsTargetUnchanged() async throws {
    let fixture = try fixture()
    let storage = fixture.storage()
    let vault = try await storage.connect(to: fixture.makeVault("Personal"), replacing: nil)
    let client = fixture.channel(vault).appendingPathComponent("client.json")
    let other = fixture.directory.appendingPathComponent("unrelated")
    let original = try Data(contentsOf: client)
    try original.write(to: other)
    try FileManager.default.removeItem(at: client)
    try FileManager.default.createSymbolicLink(at: client, withDestinationURL: other)
    do {
      _ = try await storage.enqueue(.init(kind: .add, title: "No"), for: vault)
      XCTFail("A symlink must not redirect a task operation")
    } catch {
      XCTAssertEqual(error as? TodayBridgeError, .storageUnavailable)
    }
    XCTAssertEqual(try Data(contentsOf: other), original)
  }

  func testControllerRestoresBindingAndQueueAndDisconnectPausesIt() async throws {
    let fixture = try fixture()
    let name = "PulseBridgeTests.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root)
    XCTAssertFalse(bridge.isEnabled)
    try await bridge.connect(to: fixture.makeVault("Personal"))
    XCTAssertTrue(bridge.isEnabled)
    XCTAssertEqual(bridge.connection, .waiting)
    try await bridge.add("  今日任务\n")
    XCTAssertEqual(bridge.pendingCount, 1)
    XCTAssertEqual(bridge.tasks.map(\.title), ["今日任务"])
    XCTAssertFalse(bridge.hasPendingWrite)

    let reopened = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root)
    await reopened.refresh()
    XCTAssertEqual(reopened.vaultURL, bridge.vaultURL)
    XCTAssertEqual(reopened.tasks, bridge.tasks)
    try await reopened.disconnect()
    XCTAssertEqual(reopened.connection, .off)
    XCTAssertFalse(reopened.isEnabled)
    let realVault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    XCTAssertFalse(try fixture.client(realVault).enabled)
    XCTAssertEqual(try fixture.client(realVault).operations.count, 1)
  }

  func testAddRejectsDuplicateScheduledHabitTitleWhileAllowingDuplicateQuickTasks() async throws {
    let fixture = try fixture()
    let name = "PulseDuplicateHabit.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Habits"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let habit = TodayBridgeRecordedTask(
      id: "habit-read-id", title: "Read", completed: false, source: .habit)
    let quick = TodayBridgeRecordedTask(
      id: fixture.quick.id, title: "Quick", completed: false, source: .quick)
    try fixture.publish(vault, tasks: [habit, quick])
    await bridge.refresh()

    for attempt in ["Read", "  Read  "] {
      do {
        try await bridge.add(attempt)
        XCTFail("Adding a task matching a scheduled habit should be rejected")
      } catch {
        XCTAssertEqual(error as? TodayBridgeError, .duplicateHabit("Read"))
      }
    }
    XCTAssertTrue(try fixture.client(vault).operations.isEmpty)

    try await bridge.add("Quick")
    try await bridge.add("Other")
    XCTAssertEqual(try fixture.client(vault).operations.map(\.title), ["Quick", "Other"])
  }

  func testSameCheckboxPositionSurvivesReceiptsUntilPopoverTabOrPageReentry() async throws {
    let fixture = try fixture()
    let name = "PulseTodayClicks.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Today"))
    bridge.stop()
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let a = fixture.quick
    let b = fixture.project
    let c = TodayBridgeRecordedTask(id: "habit", title: "Read", completed: false, source: .habit)
    func done(_ row: TodayBridgeRecordedTask) -> TodayBridgeRecordedTask {
      .init(id: row.id, title: row.title, completed: true, source: row.source)
    }
    try fixture.publish(vault, tasks: [a, b, c])
    await bridge.refresh()
    let presentation = TodayTaskPresentation()
    presentation.beginPopoverVisit()
    let localTasks = LocalTaskController(
      store: LocalTaskStore(fileURL: fixture.directory.appendingPathComponent("tasks.json")))
    await localTasks.refresh()
    let work = UUID()
    _ = await localTasks.createTag(id: work, name: "Work")
    let local = LocalTaskPresentation()
    var heights: [CGFloat?] = []
    func page(_ home: Bool) -> some View {
      PopoverContentTransition(page: home) {
        if home {
          HomeTaskLists(
            bridge: bridge, presentation: presentation, localTasks: localTasks,
            localPresentation: local, onEditingChanged: { _ in }, onManageTags: {},
            onHeight: { heights.append($0) })
        } else {
          Text("Another page")
        }
      }
      .environment(\.pulseReduceMotionOverride, true)
    }
    let host = NSHostingView(rootView: page(true))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: HomeView.popoverSize), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    window.orderFront(nil)
    defer { window.close() }

    func settle() async throws {
      for _ in 0..<100 {
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(15))
        if !presentation.hasPendingSubmission && !bridge.hasPendingWrite {
          host.layoutSubtreeIfNeeded()
          return
        }
      }
      XCTFail("Timed out waiting for a local queue write")
    }
    func taskScroll(in view: NSView) -> NSScrollView? {
      if let scroll = view as? NSScrollView, scroll.bounds.height > 60 { return scroll }
      return view.subviews.lazy.compactMap { taskScroll(in: $0) }.first
    }
    try await settle()
    let scroll = try XCTUnwrap(taskScroll(in: host))
    let frame = scroll.convert(scroll.bounds, to: nil)
    let height = try XCTUnwrap(heights.last ?? nil)
    heights.removeAll()

    // Always aim at the original checkbox positions, never at a new ID or frame.
    func click(row: Int = 0) throws {
      let point = NSPoint(x: frame.minX + 16, y: frame.maxY - 15 - CGFloat(row) * 32)
      for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        let event = try XCTUnwrap(
          NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1,
            pressure: type == .leftMouseDown ? 1 : 0))
        window.sendEvent(event)
      }
    }
    func expectWrite(
      _ target: TodayBridgeRecordedTask, completed: Bool, board: [TodayBridgeRecordedTask],
      code: TodayBridgeReceiptCode = .applied
    ) async throws {
      try click()
      try await settle()
      let commands = try fixture.client(vault).operations
      XCTAssertEqual(commands.count, 1)
      let command = try XCTUnwrap(commands.first)
      XCTAssertEqual(command.taskID, target.id)
      XCTAssertEqual(command.completed, completed)
      XCTAssertNil(presentation.actionErrors[vault.url])
      try fixture.publish(vault, tasks: board, receipts: [.init(id: command.id, code: code)])
      await bridge.refresh()
      await bridge.refresh()
      try await settle()
      XCTAssertEqual(bridge.pendingCount, 0)
    }

    try click()
    try click()
    try await settle()
    XCTAssertEqual(bridge.tasks.map(\.id), [b.id, c.id, a.id])
    XCTAssertTrue(try XCTUnwrap(bridge.tasks.last).isPending)
    XCTAssertEqual(scroll.convert(scroll.bounds, to: nil).maxY, frame.maxY, accuracy: 0.5)
    // Clicking the disabled row while the receipt is outstanding must not hit B.
    try await expectWrite(a, completed: true, board: [done(a), b, c])
    XCTAssertEqual(scroll.convert(scroll.bounds, to: nil).maxY, frame.maxY, accuracy: 0.5)
    XCTAssertTrue(heights.allSatisfy { abs(($0 ?? 0) - height) <= 0.5 })
    local.selectedFilter = .untagged
    try await settle()
    heights.removeAll()
    try await expectWrite(a, completed: false, board: [done(a), b, c], code: .conflict)
    let failure = try XCTUnwrap(bridge.failures.first)
    XCTAssertTrue(failure.canRetry)
    XCTAssertEqual(bridge.tasks.last, done(a).row)
    let failureHeight = try XCTUnwrap(heights.last ?? nil)
    XCTAssertGreaterThan(failureHeight, height)
    XCTAssertTrue(
      heights.allSatisfy { abs(($0 ?? 0) - failureHeight) <= 0.5 },
      "One conflict banner should resize the compact list once")
    try await bridge.dismissFailure(failure.id)
    try await settle()
    XCTAssertEqual(try XCTUnwrap(heights.last ?? nil), height, accuracy: 0.5)

    presentation.endPopoverVisit()
    presentation.beginPopoverVisit()
    try await settle()
    try await expectWrite(b, completed: true, board: [done(a), done(b), c])
    local.selectedFilter = .tag(work)
    try await settle()
    local.selectedFilter = .untagged
    try await settle()
    try await expectWrite(c, completed: true, board: [done(a), done(b), done(c)])
    host.rootView = page(false)
    try await settle()
    host.rootView = page(true)
    try await settle()
    try await expectWrite(a, completed: false, board: [a, done(b), done(c)])
    // Guard the clicked ID only. Adjacent rows can still be submitted together.
    try click()
    try click(row: 1)
    try await settle()
    let pending = try fixture.client(vault).operations
    XCTAssertEqual(Set(pending.compactMap(\.taskID)), [a.id, b.id])
    XCTAssertEqual(pending.count, 2)
    XCTAssertNil(presentation.actionErrors[vault.url])
    local.selectedFilter = .tag(work)
    try await settle()
    presentation.endPopoverVisit()
    presentation.beginPopoverVisit()
    try await settle()
    XCTAssertEqual(local.selectedFilter, .tag(work))
  }

  func testTodayTaskPaperMeasuresShortListsAndKeepsLongListComposerReachable() async throws {
    let fixture = try fixture()
    let name = "PulseTodayRendering.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Today UI"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let completed = TodayBridgeRecordedTask(
      id: fixture.project.id, title: "检查参考看板", completed: true, source: .project)
    try fixture.publish(vault, tasks: [fixture.quick, completed])
    await bridge.refresh()
    XCTAssertEqual(bridge.tasks.map(\.completed), [false, true])

    let presentation = TodayTaskPresentation()
    let localTasks = LocalTaskController(
      store: LocalTaskStore(fileURL: fixture.directory.appendingPathComponent("tasks.json")))
    let localPresentation = LocalTaskPresentation()
    var measurements: [CGFloat?] = []
    let tasks = HomeTaskLists(
      bridge: bridge, presentation: presentation, localTasks: localTasks,
      localPresentation: localPresentation, onEditingChanged: { _ in }, onManageTags: {},
      onTodayHeight: { source, height in
        XCTAssertEqual(source, vault.url)
        measurements.append(height)
      }
    ).background(PulseDesignTokens.background)
    let size = NSSize(width: HomeView.popoverSize.width, height: 360)
    let host = NSHostingView(rootView: tasks.environment(\.locale, Locale(identifier: "en")))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    window.orderFront(nil)
    defer { window.close() }
    host.layoutSubtreeIfNeeded()
    try await Task.sleep(for: .milliseconds(30))
    let shortHeight = try XCTUnwrap(measurements.last?.flatMap { $0 })
    XCTAssertGreaterThan(shortHeight, 130)
    XCTAssertLessThan(shortHeight, size.height)
    window.setContentSize(NSSize(width: size.width, height: shortHeight))

    let wrapped = TodayBridgeRecordedTask(
      id: fixture.quick.id,
      title: String(repeating: "A short Today list can still contain a long title. ", count: 3),
      completed: false, source: .quick)
    measurements.removeAll()
    try fixture.publish(vault, tasks: [wrapped, completed])
    await bridge.refresh()
    for _ in 0..<50 {
      host.layoutSubtreeIfNeeded()
      if let measurement = measurements.last?.flatMap({ $0 }), measurement > shortHeight { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let wrappedHeight = try XCTUnwrap(measurements.last?.flatMap { $0 })
    XCTAssertGreaterThan(wrappedHeight, shortHeight + 12)
    XCTAssertLessThan(wrappedHeight, size.height)
    window.setContentSize(NSSize(width: size.width, height: wrappedHeight))

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseTodayDashboardRender")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
      for language in ["en", "zh-Hans"] {
        host.rootView = tasks.environment(\.locale, Locale(identifier: language))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(
          try XCTUnwrap(bitmap.colorAt(x: 2, y: 2)).alphaComponent, 1, accuracy: 0.01)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: directory.appendingPathComponent("today-\(language)-\(appearance.rawValue).png"))
      }
    }

    let longList = (0..<16).map { index in
      TodayBridgeRecordedTask(
        id: String(format: "%064x", index), title: "Task \(index + 1)",
        completed: index.isMultiple(of: 2), source: .quick)
    }
    measurements.removeAll()
    try fixture.publish(vault, tasks: longList)
    await bridge.refresh()
    window.setContentSize(size)
    func descendant<T: NSView>(_ type: T.Type, in root: NSView, matching: (T) -> Bool) -> T? {
      if let root = root as? T, matching(root) { return root }
      for child in root.subviews {
        if let result = descendant(type, in: child, matching: matching) { return result }
      }
      return nil
    }
    func focusedComposer() async throws -> NSTextField {
      for _ in 0..<50 {
        host.layoutSubtreeIfNeeded()
        if let field = descendant(
          NSTextField.self, in: host,
          matching: {
            $0.accessibilityIdentifier() == "todayTaskTextField"
          }), field.currentEditor() != nil
        {
          return field
        }
        try await Task.sleep(for: .milliseconds(10))
      }
      return try XCTUnwrap(nil as NSTextField?, "The native Today task field must receive focus.")
    }
    host.layoutSubtreeIfNeeded()
    let field = try XCTUnwrap(descendant(NSTextField.self, in: host) {
      $0.accessibilityIdentifier() == "todayTaskTextField"
    })
    XCTAssertTrue(field.isHidden)
    XCTAssertFalse(field.isEnabled)
    presentation.beginDraft(in: vault.url)
    let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
    XCTAssertTrue(window.firstResponder === editor)
    let firstKey = try XCTUnwrap(NSEvent.keyEvent(
      with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
      windowNumber: window.windowNumber, context: nil, characters: "a",
      charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0))
    window.sendEvent(firstKey)
    XCTAssertEqual(editor.string, "a")
    XCTAssertEqual(presentation.drafts[vault.url]?.title, "a")

    let activeField = try await focusedComposer()
    XCTAssertTrue(activeField === field)
    XCTAssertTrue(measurements.contains { $0 == nil }, "Long lists request the full viewport")
    let scroll = try XCTUnwrap(
      descendant(NSScrollView.self, in: host) { ($0.documentView?.frame.height ?? 0) > size.height }
    )
    XCTAssertFalse(field.isDescendant(of: scroll))
    XCTAssertTrue(host.bounds.intersects(field.convert(field.bounds, to: host)))
    editor.setMarkedText("lin", selectedRange: NSRange(location: 3, length: 0),
      replacementRange: NSRange(location: 1, length: 0))
    XCTAssertTrue(editor.hasMarkedText())
    presentation.beginPopoverVisit()
    host.layoutSubtreeIfNeeded()
    XCTAssertTrue(field.currentEditor() === editor)
    XCTAssertTrue(editor.hasMarkedText())

    // Crossing the compact measurement threshold must keep the real field
    // editor and its pending input mounted, including the return to a tall list.
    for count in [11, 12] {
      measurements.removeAll()
      try fixture.publish(vault, tasks: Array(longList.prefix(count)))
      await bridge.refresh()
      for _ in 0..<50 {
        host.layoutSubtreeIfNeeded()
        if let report = measurements.last, (report == nil) == (count == 12) { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      let report = try XCTUnwrap(measurements.last)
      if count == 11 {
        XCTAssertGreaterThan(try XCTUnwrap(report), wrappedHeight)
      } else {
        XCTAssertNil(report)
      }
      let activeField = try await focusedComposer()
      XCTAssertTrue(activeField === field)
      XCTAssertTrue(activeField.currentEditor() === editor)
      XCTAssertTrue(editor.hasMarkedText())
      XCTAssertEqual(editor.string, "alin")
      XCTAssertEqual(presentation.drafts[vault.url]?.title, "a")
    }
    editor.insertText("临时任务", replacementRange: NSRange(location: 0, length: 4))
    XCTAssertEqual(presentation.drafts[vault.url]?.title, "临时任务")

    presentation.collapseDraft(in: vault.url)
    host.layoutSubtreeIfNeeded()
    XCTAssertEqual(presentation.drafts[vault.url]?.title, "临时任务")
    XCTAssertNil(presentation.drafts[vault.url]?.focusRequest)
    XCTAssertTrue(field.isHidden)

    presentation.beginDraft(in: vault.url)
    let reopened = try await focusedComposer()
    XCTAssertTrue(reopened === field)
    let reopenedEditor = try XCTUnwrap(reopened.currentEditor() as? NSTextView)
    XCTAssertEqual(reopenedEditor.string, "临时任务")
    reopenedEditor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    for _ in 0..<50 {
      if !presentation.hasPendingSubmission { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(bridge.pendingCount, 1)
    XCTAssertTrue(bridge.tasks.contains { $0.title == "临时任务" && $0.isPending })
    XCTAssertNil(presentation.drafts[vault.url])
  }

  func testWatcherFollowsAtomicBoardAndDirectoryReplacementAndStops() async throws {
    let fixture = try fixture()
    let name = "PulseChannel.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Events"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    await bridge.refresh()
    func expect(_ title: String) async throws {
      for _ in 0..<100 {
        if bridge.tasks.first?.title == title { return }
        try await Task.sleep(for: .milliseconds(20))
      }
      XCTFail("Missed atomic update")
    }
    try fixture.publish(vault, tasks: [fixture.quick])
    try await expect("Quick")
    let folder = fixture.channel(vault)
    let old = fixture.directory.appendingPathComponent("old")
    try FileManager.default.moveItem(at: folder, to: old)
    try FileManager.default.copyItem(at: old, to: folder)
    try fixture.publish(vault, tasks: [fixture.project])
    try await expect("Project")
    try fixture.publish(vault, tasks: [fixture.quick])
    try await expect("Quick")
    try await bridge.disconnect()
    try fixture.publish(vault, tasks: [fixture.project])
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertTrue(bridge.tasks.isEmpty)
    XCTAssertEqual(bridge.connection, .off)
  }

  func testHeartbeatExpiryWithNoFurtherWrites() async throws {
    let fixture = try fixture()
    let name = "PulseExpiry.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root)
    defer { bridge.stop() }
    try await bridge.connect(to: fixture.makeVault("Expiry"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let now = Date()
    let board = TodayBridgeBoardDocument(
      vaultID: vault.id, heartbeat: Int64((now.timeIntervalSince1970 - 11.4) * 1000),
      day: TodayBridgeStorage.dayKey(for: now), tasks: [fixture.quick])
    try JSONEncoder().encode(board).write(
      to: fixture.channel(vault).appendingPathComponent("board.json"), options: .atomic)
    await bridge.refresh()
    XCTAssertEqual(bridge.connection, .connected)
    for _ in 0..<100 where bridge.connection == .connected {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertEqual(bridge.connection, .waiting)
    XCTAssertEqual(bridge.tasks.first?.title, "Quick")
  }

  func testUnifiedTagBarRendersTodayHabitsAndCustomTagsInBothAppearances() async throws {
    let fixture = try fixture()
    let name = "PulseUnifiedTagBar.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Unified UI"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let habit = TodayBridgeRecordedTask(
      id: String(repeating: "h", count: 64), title: "阅读 30 分钟", completed: false, source: .habit)
    let doneQuick = TodayBridgeRecordedTask(
      id: fixture.quick.id, title: "整理本周文档", completed: true, source: .quick)
    try fixture.publish(vault, tasks: [habit, doneQuick])
    await bridge.refresh()
    XCTAssertEqual(bridge.tasks.map(\.source), [.habit, .quick])

    let localTasks = LocalTaskController(
      store: LocalTaskStore(fileURL: fixture.directory.appendingPathComponent("tasks.json")))
    await localTasks.refresh()
    let workID = UUID()
    let noteID = UUID()
    let createdWork = await localTasks.createTag(id: workID, name: "工作")
    let createdNote = await localTasks.createTag(id: noteID, name: "备忘")
    let savedWorkTask = await localTasks.saveTask(
      id: nil, text: "发布版本", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(createdWork)
    XCTAssertTrue(createdNote)
    XCTAssertTrue(savedWorkTask)
    let localPresentation = LocalTaskPresentation()
    let todayPresentation = TodayTaskPresentation()

    let view = HomeTaskLists(
      bridge: bridge, presentation: todayPresentation, localTasks: localTasks,
      localPresentation: localPresentation, onEditingChanged: { _ in }, onManageTags: {}
    ).background(PulseDesignTokens.background)

    let size = NSSize(width: HomeView.popoverSize.width, height: 340)
    let host = NSHostingView(rootView: view.environment(\.locale, Locale(identifier: "zh-Hans")))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    window.orderFront(nil)
    defer { window.close() }

    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseTodayDashboardRender")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    for (label, filter) in [("today", LocalTaskFilter.untagged), ("work", LocalTaskFilter.tag(workID))] {
      localPresentation.selectedFilter = filter
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(25))
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: directory.appendingPathComponent("unified-\(label)-\(appearance.rawValue).png"))
      }
    }

    // Also render Settings → Tasks with pairing, review log, and custom tag management.
    let config = AppConfig(defaults: defaults, loginItemService: TodayRenderLoginItems())
    let logController = TaskCompletionLogController(
      defaults: defaults,
      store: TaskCompletionLogStore(indexURL: fixture.directory.appendingPathComponent("idx.json")),
      vaultURLProvider: { vault.url })
    let settings = SettingsView(
      config: config,
      deepSeekConfiguration: DeepSeekConfiguration(secretStore: TodayRenderSecrets()),
      vipConfiguration: VIPConfiguration(secretStore: TodayRenderSecrets()),
      localTasks: localTasks, updates: makeInactiveUpdateController(defaults: defaults),
      destination: .tasks,
      onDeepSeekCredentialsChanged: {}, onVIPCredentialsChanged: {}, onQuit: {},
      localPresentation: localPresentation, todayBridge: bridge, completionLog: logController)
    let settingsSize = NSSize(width: 720, height: 560)
    let settingsHost = NSHostingView(
      rootView: settings.environment(\.locale, Locale(identifier: "zh-Hans")))
    window.setContentSize(settingsSize)
    window.contentView = settingsHost
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
      settingsHost.layoutSubtreeIfNeeded()
      try await Task.sleep(for: .milliseconds(25))
      let bitmap = try XCTUnwrap(
        settingsHost.bitmapImageRepForCachingDisplay(in: settingsHost.bounds))
      settingsHost.cacheDisplay(in: settingsHost.bounds, to: bitmap)
      try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
        to: directory.appendingPathComponent("settings-tasks-\(appearance.rawValue).png"))
    }
  }

  func testDynamicChromeResizesCompactHeightWithoutClippingAcrossTabs() async throws {
    let fixture = try fixture()
    let name = "PulseDynamicChrome.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let bridge = TodayTaskBridge(defaults: defaults, bridgeRoot: fixture.root, now: { fixture.now })
    try await bridge.connect(to: fixture.makeVault("Dynamic Chrome"))
    let vault = TodayBridgeVault(canonicalURL: try XCTUnwrap(bridge.vaultURL))
    let habit = TodayBridgeRecordedTask(
      id: String(repeating: "h", count: 64), title: "阅读 30 分钟", completed: false, source: .habit)
    try fixture.publish(vault, tasks: [habit])
    await bridge.refresh()

    let localTasks = LocalTaskController(
      store: LocalTaskStore(fileURL: fixture.directory.appendingPathComponent("tasks.json")))
    await localTasks.refresh()
    let workID = UUID()
    let createdWork = await localTasks.createTag(id: workID, name: "工作")
    let savedWorkTask = await localTasks.saveTask(
      id: nil, text: "发布新版本", tagIDs: [workID], newTagNames: [])
    let savedTempTask = await localTasks.saveTask(
      id: nil, text: "临时清理项", tagIDs: [workID], newTagNames: [])
    XCTAssertTrue(createdWork)
    XCTAssertTrue(savedWorkTask)
    XCTAssertTrue(savedTempTask)
    let tempTask = try XCTUnwrap(localTasks.document?.tasks.first { $0.text == "临时清理项" })

    let localPresentation = LocalTaskPresentation()
    let todayPresentation = TodayTaskPresentation()
    var reportedHeight: CGFloat?
    let rootView = HomeTaskLists(
      bridge: bridge, presentation: todayPresentation, localTasks: localTasks,
      localPresentation: localPresentation, onEditingChanged: { _ in }, onManageTags: {},
      onHeight: { reportedHeight = $0 }
    ).background(PulseDesignTokens.background)

    let host = NSHostingView(rootView: rootView.environment(\.locale, Locale(identifier: "zh-Hans")))
    let window = NSWindow(
      contentRect: NSRect(origin: .zero, size: NSSize(width: HomeView.popoverSize.width, height: 260)),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.ignoresMouseEvents = true
    window.contentView = host
    window.setFrameOrigin(NSPoint(x: -16_000, y: -16_000))
    window.orderFront(nil)
    defer { window.close() }

    func settle(until condition: () -> Bool) async throws -> CGFloat {
      for _ in 0..<60 {
        host.layoutSubtreeIfNeeded()
        if let height = reportedHeight, condition() {
          window.setContentSize(NSSize(width: HomeView.popoverSize.width, height: height))
          host.layoutSubtreeIfNeeded()
          return height
        }
        try await Task.sleep(for: .milliseconds(15))
      }
      XCTFail("Timed out waiting for compact height condition; last=\(String(describing: reportedHeight))")
      return reportedHeight ?? 0
    }

    let outputDir = FileManager.default.temporaryDirectory.appendingPathComponent(
      "PulseTaskUIRedesign", isDirectory: true)
    try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
    func export(_ stateName: String) async throws {
      try await Task.sleep(for: .milliseconds(320))
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        window.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(
          to: outputDir.appendingPathComponent("\(stateName)-\(appearance.rawValue).png"))
      }
    }

    // 1. Today base state (1 habit row)
    let todayBaseHeight = try await settle { (reportedHeight ?? 0) > 120 }
    XCTAssertLessThan(todayBaseHeight, 320)
    try await export("today")

    // 2. Open New Tag entry while on Today -> height MUST grow so card is not clipped!
    localPresentation.beginCreatingTag()
    let createTagHeight = try await settle { (reportedHeight ?? 0) > todayBaseHeight + 30 }
    XCTAssertGreaterThan(createTagHeight, todayBaseHeight + 30)
    try await export("create-tag")
    localPresentation.tagIntent = nil
    _ = try await settle { abs((reportedHeight ?? 0) - todayBaseHeight) < 2 }

    // 3. Switch to custom tag "工作" -> compact height (NOT full 520pt!)
    localPresentation.selectedFilter = .tag(workID)
    let workBaseHeight = try await settle { (reportedHeight ?? 0) > 120 && (reportedHeight ?? 0) < 360 }
    XCTAssertLessThan(workBaseHeight, 360)
    try await export("work")

    // 4. Expand composer + Options -> height grows to fit Options cleanly!
    localPresentation.beginAddingTask()
    localPresentation.quickDraft.optionsExpanded = true
    let optionsHeight = try await settle { (reportedHeight ?? 0) > workBaseHeight + 60 }
    XCTAssertGreaterThan(optionsHeight, workBaseHeight + 60)
    try await export("work-options")
    localPresentation.collapseComposer()
    _ = try await settle { abs((reportedHeight ?? 0) - workBaseHeight) < 2 }

    // 5. Delete a task -> Undo bar appears and height accounts for it cleanly!
    let deleted = await localTasks.deleteTask(id: tempTask.id)
    XCTAssertTrue(deleted)
    let undoHeight = try await settle { (reportedHeight ?? 0) > workBaseHeight - 10 }
    XCTAssertGreaterThan(undoHeight, 120)
    try await export("undo-bar")
  }

  private func fixture() throws -> BridgeFixture {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("PulseToday-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
    return BridgeFixture(directory: directory)
  }
}

private struct BridgeFixture {
  let directory: URL
  let now = Date(timeIntervalSince1970: 1_780_000_000)
  let quick = TodayBridgeRecordedTask(
    id: String(repeating: "1", count: 64), title: "Quick", completed: false, source: .quick)
  let project = TodayBridgeRecordedTask(
    id: String(repeating: "2", count: 64), title: "Project", completed: false, source: .project)

  var root: URL { directory.appendingPathComponent("ObsidianToday/v1", isDirectory: true) }
  var day: String { TodayBridgeStorage.dayKey(for: now) }

  func storage(now: Date? = nil) -> TodayBridgeStorage {
    let date = now ?? self.now
    return TodayBridgeStorage(root: root, now: { date })
  }

  func makeVault(_ name: String) throws -> URL {
    let vault = directory.appendingPathComponent(name, isDirectory: true)
    let plugin = vault.appendingPathComponent(
      ".obsidian/plugins/dora-personal-dashboard", isDirectory: true)
    try FileManager.default.createDirectory(at: plugin, withIntermediateDirectories: true)
    let manifest = Data(#"{"id":"dora-personal-dashboard","version":"0.6.10"}"#.utf8)
    try manifest.write(to: plugin.appendingPathComponent("manifest.json"))
    return vault
  }

  func channel(_ vault: TodayBridgeVault) -> URL {
    root.appendingPathComponent(vault.id, isDirectory: true)
  }

  func client(_ vault: TodayBridgeVault) throws -> TodayBridgeClientDocument {
    let data = try Data(contentsOf: channel(vault).appendingPathComponent("client.json"))
    return try JSONDecoder().decode(TodayBridgeClientDocument.self, from: data)
  }

  func publish(
    _ vault: TodayBridgeVault, tasks: [TodayBridgeRecordedTask], version: Int = 1,
    issue: TodayBridgeBoardDocument.Issue? = nil, receipts: [TodayBridgeReceipt] = [],
    at date: Date? = nil
  ) throws {
    let time = date ?? now
    let snapshot = TodayBridgeBoardDocument(
      version: version, vaultID: vault.id, heartbeat: Int64(time.timeIntervalSince1970 * 1000),
      day: TodayBridgeStorage.dayKey(for: time), tasks: tasks, issue: issue, receipts: receipts)
    let data = try JSONEncoder().encode(snapshot)
    try data.write(to: channel(vault).appendingPathComponent("board.json"), options: .atomic)
  }
}

private struct TodayRenderSecrets: SecretStoring {
  func read(account: String) throws -> String? { nil }
  func save(_ secret: String, account: String) throws {}
  func delete(account: String) throws {}
}

@MainActor
private final class TodayRenderLoginItems: LoginItemManaging {
  var status: LoginItemStatus { .notRegistered }
  func setEnabled(_ enabled: Bool) throws {}
}
