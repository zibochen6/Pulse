import Combine
import Foundation

@MainActor
final class TaskCompletionLogController: ObservableObject {
  static let defaultRelativeSubpath = "看板/待办复盘"

  private enum Key {
    static let enabled = "taskCompletionLogEnabled"
    static let relativeSubpath = "taskCompletionLogRelativeSubpath"
    static let customFolderPath = "taskCompletionLogCustomFolderPath"
  }

  @Published private(set) var isEnabled: Bool
  @Published private(set) var relativeSubpath: String
  @Published private(set) var customFolderURL: URL?
  @Published private(set) var hasPendingWrite = false
  @Published private(set) var lastError: String?

  private let defaults: UserDefaults
  private let store: TaskCompletionLogStore
  private let vaultURLProvider: @MainActor () -> URL?
  private let now: @Sendable () -> Date
  private var tailTask: Task<Error?, Never>?
  private var activeOperations = 0

  init(
    defaults: UserDefaults = .standard,
    store: TaskCompletionLogStore = TaskCompletionLogStore(),
    vaultURLProvider: @escaping @MainActor () -> URL? = { nil },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.store = store
    self.vaultURLProvider = vaultURLProvider
    self.now = now
    isEnabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
    let savedSubpath = defaults.string(forKey: Key.relativeSubpath) ?? Self.defaultRelativeSubpath
    relativeSubpath = Self.normalizedSubpath(savedSubpath) ?? Self.defaultRelativeSubpath
    if let path = defaults.string(forKey: Key.customFolderPath), !path.isEmpty {
      customFolderURL = URL(fileURLWithPath: path, isDirectory: true)
    }
  }

  var effectiveDirectoryURL: URL? {
    if let customFolderURL { return customFolderURL }
    guard let vault = vaultURLProvider() else { return nil }
    return vault.appendingPathComponent(relativeSubpath, isDirectory: true)
  }

  var isUsingVaultDefault: Bool {
    customFolderURL == nil && vaultURLProvider() != nil
  }

  func setEnabled(_ enabled: Bool) {
    guard isEnabled != enabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: Key.enabled)
  }

  @discardableResult
  func setRelativeSubpath(_ raw: String) -> Bool {
    guard let normalized = Self.normalizedSubpath(raw) else {
      lastError = PulseLocalization.string("Enter a relative folder path inside your vault.")
      return false
    }
    relativeSubpath = normalized
    defaults.set(normalized, forKey: Key.relativeSubpath)
    lastError = nil
    return true
  }

  func setCustomFolder(_ url: URL) {
    let normalized = url.standardizedFileURL
    customFolderURL = normalized
    defaults.set(normalized.path, forKey: Key.customFolderPath)
    lastError = nil
  }

  func resetToVaultDefault() {
    customFolderURL = nil
    defaults.removeObject(forKey: Key.customFolderPath)
    lastError = nil
  }

  func dismissError() { lastError = nil }

  func handleLocalCompletion(
    task: LocalTask, previousLastCompletedDay: Date?, groupName: String, completed: Bool,
    at date: Date
  ) {
    guard isEnabled, let directory = effectiveDirectoryURL else { return }
    if task.repeatsDaily {
      let targetDate = completed ? date : (previousLastCompletedDay ?? date)
      let day = TodayBridgeStorage.dayKey(for: targetDate)
      let key = TaskCompletionLogEntryKey.localRepeating(taskID: task.id, day: day)
      if completed {
        let entry = TaskCompletionLogEntry(
          key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date),
          groupName: groupName, title: task.text)
        enqueue { [store] in try await store.record(entry, in: directory) }
      } else {
        enqueue { [store] in try await store.remove(key: key, fallbackDay: day, in: directory) }
      }
    } else {
      let day = TodayBridgeStorage.dayKey(for: date)
      let key = TaskCompletionLogEntryKey.local(taskID: task.id)
      if completed {
        let entry = TaskCompletionLogEntry(
          key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date),
          groupName: groupName, title: task.text)
        enqueue { [store] in try await store.record(entry, in: directory) }
      } else {
        enqueue { [store] in try await store.remove(key: key, fallbackDay: day, in: directory) }
      }
    }
  }

  func handleLocalTaskUpdated(task: LocalTask, groupName: String) {
    guard isEnabled, task.completed, let directory = effectiveDirectoryURL else { return }
    let key: String?
    if task.repeatsDaily {
      key = task.lastCompletedDay.map {
        TaskCompletionLogEntryKey.localRepeating(
          taskID: task.id, day: TodayBridgeStorage.dayKey(for: $0))
      }
    } else {
      key = TaskCompletionLogEntryKey.local(taskID: task.id)
    }
    guard let key else { return }
    enqueue { [store] in
      try await store.updateIfLogged(key: key, title: task.text, groupName: groupName, in: directory)
    }
  }

  func handleLocalTagRenamed(tagID: UUID, newName: String, tasks: [LocalTask]) {
    guard isEnabled else { return }
    for task in tasks where task.completed && task.tagIDs.contains(tagID) {
      handleLocalTaskUpdated(task: task, groupName: newName)
    }
  }

  func handleTodayCompletion(task: TodayBridgeTask, day: String, completed: Bool, at date: Date) {
    guard isEnabled, let directory = effectiveDirectoryURL else { return }
    let key = TaskCompletionLogEntryKey.today(taskID: task.id, source: task.source, day: day)
    let groupName = PulseLocalization.string("Today Tasks")
    if completed {
      let entry = TaskCompletionLogEntry(
        key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date),
        groupName: groupName, title: task.title)
      enqueue { [store] in try await store.record(entry, in: directory) }
    } else {
      enqueue { [store] in try await store.remove(key: key, fallbackDay: day, in: directory) }
    }
  }

  func handleTodayConnectedSnapshot(day: String, tasks: [TodayBridgeTask]) {
    guard isEnabled, let directory = effectiveDirectoryURL else { return }
    let groupName = PulseLocalization.string("Today Tasks")
    let timestamp = now()
    enqueue { [store] in
      try await store.reconcileTodaySnapshot(
        day: day, tasks: tasks, groupName: groupName, completedAt: timestamp, in: directory)
    }
  }

  /// Flushes any completed non-repeating tasks that are missing from the review
  /// log, waiting behind queued writes so existing completion timestamps survive.
  func ensureBatchLogged(_ items: [(task: LocalTask, groupName: String, completedAt: Date)])
    async throws
  {
    guard isEnabled else {
      let error = TaskCompletionLogError.loggingDisabled
      lastError = error.localizedDescription
      throw error
    }
    guard let directory = effectiveDirectoryURL else {
      let error = TaskCompletionLogError.folderNotConfigured
      lastError = error.localizedDescription
      throw error
    }
    guard !items.isEmpty else { return }
    let entries = items.map { item in
      let day = TodayBridgeStorage.dayKey(for: item.completedAt)
      return TaskCompletionLogEntry(
        key: TaskCompletionLogEntryKey.local(taskID: item.task.id),
        day: day,
        time: TaskCompletionLogEntry.timeString(for: item.completedAt),
        groupName: item.groupName,
        title: item.task.text)
    }
    if let error = await schedule({ [store] in
      try await store.ensureLogged(entries, in: directory)
    }).value {
      throw error
    }
  }

  func waitForIdle() async {
    while let task = tailTask {
      _ = await task.value
      if activeOperations == 0 { return }
    }
  }

  static func normalizedSubpath(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
    let segments = trimmed.split(separator: "/").map(String.init)
    guard !segments.isEmpty,
      segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    return segments.joined(separator: "/")
  }

  private func enqueue(_ operation: @escaping @Sendable () async throws -> Void) {
    _ = schedule(operation)
  }

  @discardableResult
  private func schedule(_ operation: @escaping @Sendable () async throws -> Void)
    -> Task<Error?, Never>
  {
    let previous = tailTask
    activeOperations += 1
    if !hasPendingWrite { hasPendingWrite = true }
    let job = Task<Error?, Never> { @MainActor [weak self] in
      if let previous { _ = await previous.value }
      var failure: Error?
      do {
        try await operation()
      } catch {
        failure = error
        self?.lastError = error.localizedDescription
      }
      guard let self else { return failure }
      self.activeOperations -= 1
      if self.activeOperations == 0 {
        self.hasPendingWrite = false
        self.tailTask = nil
      }
      return failure
    }
    tailTask = job
    return job
  }
}
