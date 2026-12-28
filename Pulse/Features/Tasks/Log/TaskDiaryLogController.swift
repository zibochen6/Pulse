import Combine
import Foundation

@MainActor
final class TaskDiaryLogController: ObservableObject {
  static let defaultPathTemplate = TaskDiaryLogPathTemplate.defaultRaw

  private enum Key {
    static let enabled = "taskDiaryLogEnabled"
    static let pathTemplate = "taskDiaryLogPathTemplate"
  }

  @Published private(set) var isEnabled: Bool
  @Published private(set) var pathTemplate: String
  @Published private(set) var hasPendingWrite = false
  @Published private(set) var lastError: String?

  private let defaults: UserDefaults
  private let store: TaskDiaryLogStore
  private let vaultURLProvider: @MainActor () -> URL?
  private let now: @Sendable () -> Date
  private var tailTask: Task<Error?, Never>?
  private var activeOperations = 0

  init(
    defaults: UserDefaults = .standard,
    store: TaskDiaryLogStore = TaskDiaryLogStore(),
    vaultURLProvider: @escaping @MainActor () -> URL? = { nil },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.store = store
    self.vaultURLProvider = vaultURLProvider
    self.now = now
    isEnabled = defaults.object(forKey: Key.enabled) as? Bool ?? true
    let savedTemplate = defaults.string(forKey: Key.pathTemplate) ?? Self.defaultPathTemplate
    pathTemplate = TaskDiaryLogPathTemplate.normalized(savedTemplate) ?? Self.defaultPathTemplate
  }

  var effectiveVaultURL: URL? {
    vaultURLProvider()
  }

  private var compiledTemplate: TaskDiaryLogPathTemplate {
    TaskDiaryLogPathTemplate(validating: pathTemplate) ?? .default
  }

  func previewRelativePath(for date: Date? = nil) -> String {
    let day = TodayBridgeStorage.dayKey(for: date ?? now())
    return compiledTemplate.relativePath(forDay: day) ?? Self.defaultPathTemplate
  }

  func previewFileURL(for date: Date? = nil) -> URL? {
    guard let vault = vaultURLProvider() else { return nil }
    let day = TodayBridgeStorage.dayKey(for: date ?? now())
    return compiledTemplate.resolveURL(forDay: day, in: vault)
  }

  func setEnabled(_ enabled: Bool) {
    guard isEnabled != enabled else { return }
    isEnabled = enabled
    defaults.set(enabled, forKey: Key.enabled)
  }

  @discardableResult
  func setPathTemplate(_ raw: String) -> Bool {
    guard let normalized = TaskDiaryLogPathTemplate.normalized(raw) else {
      lastError = TaskDiaryLogError.invalidPathTemplate.localizedDescription
      return false
    }
    pathTemplate = normalized
    defaults.set(normalized, forKey: Key.pathTemplate)
    lastError = nil
    return true
  }

  func resetPathTemplate() {
    pathTemplate = Self.defaultPathTemplate
    defaults.removeObject(forKey: Key.pathTemplate)
    lastError = nil
  }

  func dismissError() { lastError = nil }

  func handleLocalCompletion(
    task: LocalTask, previousLastCompletedDay: Date?, completed: Bool, at date: Date
  ) {
    guard isEnabled, let vault = vaultURLProvider() else { return }
    let template = compiledTemplate
    if task.repeatsDaily {
      let targetDate = completed ? date : (previousLastCompletedDay ?? date)
      let day = TodayBridgeStorage.dayKey(for: targetDate)
      let key = TaskCompletionLogEntryKey.localRepeating(taskID: task.id, day: day)
      if completed {
        let entry = TaskDiaryLogEntry(
          key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date), title: task.text)
        enqueue { [store] in try await store.record(entry, in: vault, pathTemplate: template) }
      } else {
        enqueue { [store] in
          try await store.remove(key: key, fallbackDay: day, in: vault, pathTemplate: template)
        }
      }
    } else {
      let day = TodayBridgeStorage.dayKey(for: date)
      let key = TaskCompletionLogEntryKey.local(taskID: task.id)
      if completed {
        let entry = TaskDiaryLogEntry(
          key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date), title: task.text)
        enqueue { [store] in try await store.record(entry, in: vault, pathTemplate: template) }
      } else {
        enqueue { [store] in
          try await store.remove(key: key, fallbackDay: day, in: vault, pathTemplate: template)
        }
      }
    }
  }

  func handleLocalTaskUpdated(task: LocalTask) {
    guard isEnabled, task.completed, let vault = vaultURLProvider() else { return }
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
    let template = compiledTemplate
    enqueue { [store] in
      try await store.updateIfLogged(key: key, title: task.text, in: vault, pathTemplate: template)
    }
  }

  func handleTodayCompletion(task: TodayBridgeTask, day: String, completed: Bool, at date: Date) {
    guard isEnabled, let vault = vaultURLProvider() else { return }
    let template = compiledTemplate
    let key = TaskCompletionLogEntryKey.today(taskID: task.id, source: task.source, day: day)
    if completed {
      let entry = TaskDiaryLogEntry(
        key: key, day: day, time: TaskCompletionLogEntry.timeString(for: date), title: task.title)
      enqueue { [store] in try await store.record(entry, in: vault, pathTemplate: template) }
    } else {
      enqueue { [store] in
        try await store.remove(key: key, fallbackDay: day, in: vault, pathTemplate: template)
      }
    }
  }

  func handleTodayConnectedSnapshot(day: String, tasks: [TodayBridgeTask]) {
    guard isEnabled, let vault = vaultURLProvider() else { return }
    let template = compiledTemplate
    let timestamp = now()
    enqueue { [store] in
      try await store.reconcileTodaySnapshot(
        day: day, tasks: tasks, completedAt: timestamp, in: vault, pathTemplate: template)
    }
  }

  /// Flushes any completed non-repeating tasks missing from their daily note,
  /// waiting behind queued writes so original completion timestamps survive.
  /// Fails closed when diary sync is disabled or no Obsidian vault is connected.
  func ensureBatchLogged(_ items: [(task: LocalTask, groupName: String, completedAt: Date)])
    async throws
  {
    guard isEnabled else {
      let error = TaskDiaryLogError.loggingDisabled
      lastError = error.localizedDescription
      throw error
    }
    guard let vault = vaultURLProvider() else {
      let error = TaskDiaryLogError.vaultNotConfigured
      lastError = error.localizedDescription
      throw error
    }
    guard !items.isEmpty else { return }
    let template = compiledTemplate
    let entries = items.map { item in
      let day = TodayBridgeStorage.dayKey(for: item.completedAt)
      return TaskDiaryLogEntry(
        key: TaskCompletionLogEntryKey.local(taskID: item.task.id),
        day: day,
        time: TaskCompletionLogEntry.timeString(for: item.completedAt),
        title: item.task.text)
    }
    if let error = await schedule({ [store] in
      try await store.ensureLogged(entries, in: vault, pathTemplate: template)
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
