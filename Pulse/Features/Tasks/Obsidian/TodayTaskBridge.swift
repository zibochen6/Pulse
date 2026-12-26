import Combine
import Darwin
import Foundation

@MainActor
final class TodayTaskBridge: ObservableObject {
  private static let vaultPreference = "todayBridgeVaultPath"

  @Published private(set) var vaultURL: URL?
  @Published private(set) var currentDay: String?
  @Published private(set) var tasks: [TodayBridgeTask] = []
  @Published private(set) var connection: TodayBridgeConnection = .off
  @Published private(set) var pendingCount = 0
  @Published private(set) var failures: [TodayBridgeFailure] = []
  @Published private(set) var hasPendingWrite = false

  var isEnabled: Bool { vaultURL != nil }
  var onTaskCompletionChanged: ((TodayBridgeTask, String, Bool, Date) -> Void)?
  var onConnectedSnapshot: ((String, [TodayBridgeTask]) -> Void)?

  private let defaults: UserDefaults
  private let storage: TodayBridgeStorage
  private var vault: TodayBridgeVault?
  private var lastObserved: ContinuousClock.Instant?
  private var running = false
  private var watcher: ChannelWatcher?
  private lazy var deadline = RefreshDeadline { [weak self] in self?.scheduleChange(immediate: true)
  }
  private var changes: Task<Void, Never>?
  private var dayChanged: AnyCancellable?
  private var watchID = 0
  private var configurationInFlight = false
  private var generation = 0
  private var writes = 0

  init(
    defaults: UserDefaults = .standard, bridgeRoot: URL = TodayBridgeStorage.defaultRoot,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.defaults = defaults
    storage = TodayBridgeStorage(root: bridgeRoot, now: now)
    if let path = defaults.string(forKey: Self.vaultPreference) {
      let url = URL(fileURLWithPath: path, isDirectory: true)
      vault = TodayBridgeVault(canonicalURL: url)
      vaultURL = url
      connection = .waiting
    }
  }

  deinit {
    changes?.cancel()
  }

  func start() {
    guard vault != nil, !running else { return }
    running = true
    dayChanged = NotificationCenter.default.publisher(for: .NSCalendarDayChanged)
      .receive(on: RunLoop.main).sink { [weak self] _ in self?.scheduleChange() }
    scheduleChange(immediate: true)
  }

  func stop() {
    running = false
    watchID &+= 1
    watcher = nil
    dayChanged = nil
    deadline.clear()
    changes?.cancel()
    changes = nil
  }

  private func scheduleChange(immediate: Bool = false) {
    guard running, changes == nil else { return }
    let ticket = watchID
    changes = Task { [weak self] in
      if !immediate {
        do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
      }
      guard let self, !Task.isCancelled, ticket == self.watchID else { return }
      self.changes = nil
      await self.refresh()
    }
  }

  private func observe(_ vault: TodayBridgeVault) async {
    guard watcher == nil, running else { return }
    let ticket = watchID
    guard let fd = await storage.openChannel(vault) else { return }
    guard running, ticket == watchID, watcher == nil else {
      close(fd)
      return
    }
    watcher = ChannelWatcher(fd: fd) { [weak self] removed in
      guard let self, self.watchID == ticket else { return }
      if removed { self.watcher = nil }
      self.scheduleChange()
    }
  }

  private func scheduleDeadline(_ expiry: TimeInterval? = nil) {
    guard running else { return }
    // Heartbeat expiry also handles a plugin that closes without a final write.
    let fallback: TimeInterval = watcher == nil ? 5 : 60
    let delay = min(fallback, expiry ?? fallback)
    deadline.schedule(after: delay, tolerance: 0.1)
  }

  func connect(to selection: URL) async throws {
    try beginConfiguration()
    defer { endConfiguration() }
    let selected = try await storage.connect(to: selection, replacing: vault)
    defaults.set(selected.url.path, forKey: Self.vaultPreference)
    if selected != vault { reset(to: selected) }
    await refreshSelection(selected, generation: generation)
    start()
  }

  func disconnect() async throws {
    try beginConfiguration()
    defer { endConfiguration() }
    if let vault { try await storage.disconnect(vault) }
    defaults.removeObject(forKey: Self.vaultPreference)
    reset(to: nil)
  }

  func refresh() async {
    guard let vault else { return }
    guard !configurationInFlight else {
      scheduleDeadline()
      return
    }
    let ticket = generation
    await observe(vault)
    guard ticket == generation, !configurationInFlight else { return }
    await refreshSelection(vault, generation: ticket)
  }

  func add(_ title: String) async throws {
    let text = title.components(separatedBy: .newlines).joined(separator: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { throw TodayBridgeError.emptyTask }
    if tasks.contains(where: {
      $0.source == .habit
        && $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == text
    }) {
      throw TodayBridgeError.duplicateHabit(text)
    }
    try await enqueue(TodayBridgeOperation(kind: .add, title: text))
  }

  func setCompleted(_ completed: Bool, taskID: String) async throws {
    let (task, day) = try target(taskID)
    guard task.completed != completed else { return }
    try await enqueue(.targeting(task, day: day, kind: .complete, completed: completed))
    onTaskCompletionChanged?(task, day, completed, .now)
  }

  func delete(taskID: String) async throws {
    let (task, day) = try target(taskID)
    try await enqueue(.targeting(task, day: day, kind: .delete))
  }

  func retry(_ failureID: String) async throws {
    try await write { storage, vault in
      try await storage.resolveFailure(failureID, retry: true, for: vault)
    }
  }

  func dismissFailure(_ failureID: String) async throws {
    try await write { storage, vault in
      try await storage.resolveFailure(failureID, retry: false, for: vault)
    }
  }

  private func refreshSelection(_ vault: TodayBridgeVault, generation: Int) async {
    do {
      apply(try await storage.refresh(vault), generation: generation)
    } catch {
      guard generation == self.generation else { return }
      let next: TodayBridgeConnection =
        (error as? TodayBridgeError) == .protocolMismatch ? .protocolMismatch : .storageUnavailable
      if next != connection { connection = next }
      scheduleDeadline()
    }
  }

  private func enqueue(_ operation: TodayBridgeOperation) async throws {
    guard connection != .protocolMismatch else { throw TodayBridgeError.protocolMismatch }
    try await write { storage, vault in try await storage.enqueue(operation, for: vault) }
  }

  private func target(_ taskID: String) throws -> (TodayBridgeTask, String) {
    guard let day = currentDay, let task = tasks.first(where: { $0.id == taskID }) else {
      throw TodayBridgeError.taskChanged
    }
    guard !task.isPending else { throw TodayBridgeError.stillPending }
    return (task, day)
  }

  private func write(
    _ change: (TodayBridgeStorage, TodayBridgeVault) async throws -> TodayBridgeSessionState
  ) async throws {
    guard let vault else { throw TodayBridgeError.notConnected }
    guard !configurationInFlight else { throw TodayBridgeError.stillPending }
    let generation = generation
    beginWrite()
    defer { endWrite() }
    do {
      apply(try await change(storage, vault), generation: generation)
    } catch {
      await refresh()
      throw error
    }
  }

  private func apply(_ state: TodayBridgeSessionState, generation: Int) {
    guard generation == self.generation,
      lastObserved.map({ state.observedAt >= $0 }) ?? true
    else { return }
    lastObserved = state.observedAt
    scheduleDeadline(state.expiresIn)
    // A new day's habits can be identical to yesterday's rows.
    if currentDay != state.day { currentDay = state.day }
    if state.connection != connection { connection = state.connection }
    if state.tasks != tasks { tasks = state.tasks }
    if state.operations.count != pendingCount { pendingCount = state.operations.count }
    if state.failures != failures { failures = state.failures }
    if state.connection == .connected, let day = state.day {
      let confirmed = state.tasks.filter { !$0.isPending }
      if !confirmed.isEmpty { onConnectedSnapshot?(day, confirmed) }
    }
  }

  private func reset(to vault: TodayBridgeVault?) {
    stop()
    generation += 1
    self.vault = vault
    vaultURL = vault?.url
    connection = vault == nil ? .off : .waiting
    currentDay = nil
    tasks = []
    pendingCount = 0
    failures = []
    lastObserved = nil
  }

  private func beginConfiguration() throws {
    guard !hasPendingWrite else { throw TodayBridgeError.stillPending }
    configurationInFlight = true
    beginWrite()
  }

  private func endConfiguration() {
    configurationInFlight = false
    endWrite()
  }

  private func beginWrite() {
    writes += 1
    if writes == 1 { hasPendingWrite = true }
  }

  private func endWrite() {
    writes -= 1
    if writes == 0 { hasPendingWrite = false }
  }
}

// The source owns the descriptor until its cancellation handler runs, including
// when a vault is switched while an old event is queued.
private final class ChannelWatcher {
  private let source: DispatchSourceFileSystemObject

  @MainActor
  init(fd: Int32, changed: @escaping @MainActor @Sendable (Bool) -> Void) {
    let removed: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
    source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: fd, eventMask: removed.union([.write, .attrib]), queue: .main)
    source.setCancelHandler { close(fd) }
    source.setEventHandler { [weak self] in
      guard let self else { return }
      changed(!self.source.data.isDisjoint(with: removed))
    }
    source.resume()
  }

  deinit { source.cancel() }
}
