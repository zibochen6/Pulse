import Combine
import Foundation

/// Enough information to repeat a failed completion faithfully. Repeating tasks
/// also carry the intended completion instant, so a retry after midnight still
/// records the day the user clicked instead of silently moving to today.
struct LocalTaskCompletionFailure: Equatable, Sendable {
  let taskID: UUID
  let completed: Bool
  let repeatsDaily: Bool
  let completedAt: Date
  let message: String
}

@MainActor
final class LocalTaskController: ObservableObject {
  enum InitialLoadState: Equatable {
    case loading
    case failed(String)
    case loaded
  }

  @Published private(set) var document: LocalTaskDocument?
  @Published private(set) var isLoading = false
  @Published private(set) var isSaving = false
  @Published private(set) var pendingTaskIDs = Set<UUID>()
  @Published private(set) var errorMessage: String?
  @Published private(set) var completionFailures: [UUID: LocalTaskCompletionFailure] = [:]

  @Published private(set) var deletionHistory: [LocalDeletionReceipt] = []
  @Published private(set) var isUndoing = false
  @Published private(set) var isArchiving = false
  private var uncertainDeletions: [UUID: LocalDeletionReceipt] = [:]
  private var pendingCreationIDs = Set<UUID>()

  private let store: any LocalTaskStoring
  var onTaskCompletionChanged: ((LocalTask, Date?, String, Bool, Date) -> Void)?
  var onTaskUpdated: ((LocalTask, String) -> Void)?
  var onTagRenamed: ((UUID, String, [LocalTask]) -> Void)?
  var onArchiveTasks: (([(task: LocalTask, groupName: String, completedAt: Date)]) async throws -> Void)?
  private var appliedObservation: ContinuousClock.Instant?
  private var activeSaves = 0
  private var issuedOperation = 0
  private var errorOperation = 0
  private var initialLoadError: String?

  var initialLoadState: InitialLoadState {
    if document != nil { return .loaded }
    if !isLoading, let initialLoadError { return .failed(initialLoadError) }
    return .loading
  }

  init(store: any LocalTaskStoring = LocalTaskStore()) { self.store = store }

  func refresh() async {
    guard !isLoading else { return }
    let operation = nextOperation()
    isLoading = true
    defer { isLoading = false }
    do {
      apply(try await store.load())
      if !isSaving { updateError(nil, operation: operation) }
    } catch {
      let message = message(for: error)
      if document == nil { initialLoadError = message }
      updateError(message, operation: operation)
    }
  }

  func tasks(matching filter: LocalTaskFilter) -> [LocalTask] {
    matching(document?.tasks ?? [], filter: filter)
  }

  func saveTask(
    id: UUID?, text: String, tagIDs: Set<UUID>, newTagNames: [String], repeatsDaily: Bool = false,
    creationID: UUID = UUID()
  ) async -> Bool {
    let intentID = id ?? creationID
    guard !pendingCreationIDs.contains(intentID) else { return false }
    pendingCreationIDs.insert(intentID)
    defer { pendingCreationIDs.remove(intentID) }
    let saved = await perform(
      .saveTask(
        id: id, text: text, tagIDs: tagIDs, newTagNames: newTagNames, repeatsDaily: repeatsDaily,
        creationID: creationID))
    if saved, let id, let updated = document?.tasks.first(where: { $0.id == id }) {
      onTaskUpdated?(updated, groupName(for: updated))
    }
    return saved
  }

  /// Register pending at the click boundary; duplicate clicks cannot queue a
  /// second intent before the asynchronous operation begins.
  @discardableResult
  func setCompleted(_ completed: Bool, taskID: UUID) -> Task<Void, Never>? {
    // The click is the moment that matters; capture it before the queued
    // mutation runs so a slow save cannot shift a daily completion to the
    // next day.
    performCompletion(completed, taskID: taskID, completedAt: .now)
  }

  /// Retries a failed completion with the data recorded for it, so a repeating
  /// task keeps its original day instead of moving to the retry's day.
  @discardableResult
  func retryCompletion(_ failure: LocalTaskCompletionFailure) -> Task<Void, Never>? {
    guard failure.completed, failure.repeatsDaily else {
      return setCompleted(failure.completed, taskID: failure.taskID)
    }
    return performCompletion(true, taskID: failure.taskID, completedAt: failure.completedAt)
  }

  /// Re-arms daily tasks completed on an earlier day. Safe to call every time
  /// the popover opens: the store short-circuits when nothing is stale.
  ///
  /// This is background maintenance rather than a user save, so it never raises
  /// `isSaving` (which would disable typing mid-composition) and it never clears
  /// a failure the user still has to act on.
  func resetRepeatingTasks() async {
    guard document != nil else { return }
    let operation = nextOperation()
    _ = await performMutation(
      .resetRepeatingTasks(today: .now), operation: operation, clearsError: false)
  }

  func createTag(id: UUID, name: String) async -> Bool {
    guard !pendingCreationIDs.contains(id) else { return false }
    pendingCreationIDs.insert(id)
    defer { pendingCreationIDs.remove(id) }
    return await perform(.createTag(id: id, name: name))
  }

  func deleteTask(id: UUID) async -> Bool {
    guard !pendingTaskIDs.contains(id), !isUndoing else { return false }
    pendingTaskIDs.insert(id)
    defer { pendingTaskIDs.remove(id) }
    let saved = await perform(.deleteTask(id))
    let confirmedDeleted = document?.tasks.contains(where: { $0.id == id }) == false
    if saved || confirmedDeleted { completionFailures.removeValue(forKey: id) }
    return saved || confirmedDeleted
  }

  /// Archives all completed, non-repeating tasks currently in `filter`. If an
  /// archive log callback is installed, every entry must be verified there
  /// before any task is removed from `tasks.json`.
  func archiveCompleted(filter: LocalTaskFilter) async -> Bool {
    let operation = nextOperation()
    guard let document else {
      updateError(
        PulseLocalization.string(
          "Reload your tasks before making changes. The saved file has not been changed."),
        operation: operation)
      return false
    }
    guard !isUndoing, !isArchiving else { return false }
    let candidates = matching(document.tasks, filter: filter).filter {
      $0.completed && !$0.repeatsDaily
    }
    guard !candidates.isEmpty else { return false }
    let ids = Set(candidates.map(\.id))
    guard ids.isDisjoint(with: pendingTaskIDs), ids.isDisjoint(with: pendingCreationIDs) else {
      return false
    }
    isArchiving = true
    pendingTaskIDs.formUnion(ids)
    beginSaving()
    defer {
      pendingTaskIDs.subtract(ids)
      isArchiving = false
      endSaving()
    }
    let archivedAt = Date()
    let listName = Self.listName(for: filter, in: document)
    if let onArchiveTasks {
      let payload = candidates.map { task in
        (task: task, groupName: groupName(for: task), completedAt: archivedAt)
      }
      do {
        try await onArchiveTasks(payload)
      } catch {
        updateError(message(for: error), operation: operation)
        return false
      }
    }
    let saved = await performMutation(
      .archiveCompletedTasks(ids: ids, filter: filter, listName: listName), operation: operation)
    let remainingIDs = Set(self.document?.tasks.map(\.id) ?? [])
    let archivedIDs = ids.subtracting(remainingIDs)
    if saved || !archivedIDs.isEmpty {
      completionFailures = completionFailures.filter { !archivedIDs.contains($0.key) }
    }
    return saved || archivedIDs == ids
  }

  /// LIFO, app-session history. Failed restores retain their receipt for retry.
  func undoDeletion() async -> Bool {
    guard !isUndoing, !isSaving, let receipt = deletionHistory.last else { return false }
    isUndoing = true
    defer { isUndoing = false }
    let saved = await perform(receipt.restoreMutation)
    if saved { deletionHistory.removeAll { $0.id == receipt.id } }
    return saved
  }

  private func rememberDeletion(_ receipt: LocalDeletionReceipt) {
    // A verified attempt supersedes older uncertain attempts. A newer receipt
    // must survive an older reply, and confirmed operations retain their own
    // identity (the same UUID may have been restored externally and deleted again).
    uncertainDeletions = uncertainDeletions.filter {
      !$0.value.hasSameTarget(as: receipt) || $0.value.deletedAt > receipt.deletedAt
    }
    guard !deletionHistory.contains(where: { $0.id == receipt.id }) else { return }
    deletionHistory.append(receipt)
    deletionHistory.sort { $0.deletedAt < $1.deletedAt }
    if deletionHistory.count > 20 { deletionHistory.removeFirst(deletionHistory.count - 20) }
  }

  private func retainUncertainDeletion(_ receipt: LocalDeletionReceipt) {
    // A failed retry captures the latest transaction contents. Keep only that
    // attempt per target, independently of callback and dictionary iteration order.
    guard
      !deletionHistory.contains(where: {
        $0.hasSameTarget(as: receipt) && $0.deletedAt >= receipt.deletedAt
      }),
      !uncertainDeletions.values.contains(where: {
        $0.hasSameTarget(as: receipt) && $0.deletedAt >= receipt.deletedAt
      })
    else { return }
    uncertainDeletions = uncertainDeletions.filter { !$0.value.hasSameTarget(as: receipt) }
    uncertainDeletions[receipt.id] = receipt
  }

  func renameTag(id: UUID, name: String) async -> Bool {
    let saved = await perform(.renameTag(id: id, name: name))
    if saved {
      let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
      let resolved = document?.tags.first(where: { $0.id == id })?.name ?? trimmed
      onTagRenamed?(id, resolved, document?.tasks ?? [])
    }
    return saved
  }
  func deleteTag(id: UUID) async -> Bool {
    let taskIDs = Set(document?.tasks.filter { $0.tagIDs.contains(id) }.map(\.id) ?? [])
    guard !isUndoing, !pendingCreationIDs.contains(id),
      taskIDs.isDisjoint(with: pendingTaskIDs), taskIDs.isDisjoint(with: pendingCreationIDs)
    else { return false }
    pendingCreationIDs.insert(id)
    pendingTaskIDs.formUnion(taskIDs)
    defer {
      pendingCreationIDs.remove(id)
      pendingTaskIDs.subtract(taskIDs)
    }
    let saved = await perform(.deleteTag(id))
    let confirmedDeleted = document?.tags.contains(where: { $0.id == id }) == false
    if saved || confirmedDeleted {
      let remainingIDs = Set(document?.tasks.map(\.id) ?? [])
      completionFailures = completionFailures.filter { remainingIDs.contains($0.key) }
    }
    return saved || confirmedDeleted
  }

  /// Reorders a tag. The same pending guard as tag creation stops a second
  /// drag or a keyboard repeat from queueing a competing write for one tag.
  func moveTag(id: UUID, toIndex: Int) async -> Bool {
    guard !pendingCreationIDs.contains(id) else { return false }
    pendingCreationIDs.insert(id)
    defer { pendingCreationIDs.remove(id) }
    return await perform(.moveTag(id: id, toIndex: toIndex))
  }

  func dismissError() { errorMessage = nil }
  func dismissCompletionFailure(taskID: UUID) { completionFailures.removeValue(forKey: taskID) }

  /// Shared completion path used by clicks and by recorded retries, so both
  /// reserve the pending marker and pick the same store mutation.
  private func performCompletion(_ completed: Bool, taskID: UUID, completedAt: Date) -> Task<
    Void, Never
  >? {
    guard let task = document?.tasks.first(where: { $0.id == taskID }),
      !pendingTaskIDs.contains(taskID)
    else { return nil }
    let previousLastCompletedDay = task.lastCompletedDay
    pendingTaskIDs.insert(taskID)
    let operation = nextOperation()
    beginSaving()
    return Task {
      defer {
        pendingTaskIDs.remove(taskID)
        endSaving()
      }
      // Daily completion goes through `.completeRepeating`, which records the
      // day and is idempotent within it; un-completing uses the plain mutation.
      let mutation: LocalTaskMutation
      if completed && task.repeatsDaily {
        mutation = .completeRepeating(taskID: taskID, completedAt: completedAt)
      } else {
        mutation = .setCompleted(taskID: taskID, completed: completed)
      }
      let saved = await performMutation(
        mutation, operation: operation,
        completionIntent: LocalTaskCompletionIntent(
          taskID: taskID, completed: completed, repeatsDaily: task.repeatsDaily,
          completedAt: completedAt))
      if saved {
        let updated = document?.tasks.first(where: { $0.id == taskID }) ?? task
        onTaskCompletionChanged?(
          updated, previousLastCompletedDay, groupName(for: updated), completed, completedAt)
      }
    }
  }

  private func groupName(for task: LocalTask) -> String {
    if let tagID = task.tagIDs.first,
      let tag = document?.tags.first(where: { $0.id == tagID })
    {
      return tag.name
    }
    return PulseLocalization.string("Todo")
  }

  private static func listName(for filter: LocalTaskFilter, in document: LocalTaskDocument)
    -> String
  {
    if case .tag(let id) = filter, let tag = document.tags.first(where: { $0.id == id }) {
      return tag.name
    }
    return PulseLocalization.string("Todo")
  }

  private func matching(_ tasks: [LocalTask], filter: LocalTaskFilter) -> [LocalTask] {
    switch filter {
    case .all: return tasks
    case .untagged: return tasks.filter { $0.tagIDs.isEmpty }
    case .tag(let id): return tasks.filter { $0.tagIDs.contains(id) }
    }
  }

  private func perform(_ mutation: LocalTaskMutation) async -> Bool {
    let operation = nextOperation()
    guard document != nil else {
      updateError(
        PulseLocalization.string(
          "Reload your tasks before making changes. The saved file has not been changed."),
        operation: operation)
      return false
    }
    beginSaving()
    defer { endSaving() }
    return await performMutation(mutation, operation: operation)
  }

  private func performMutation(
    _ mutation: LocalTaskMutation, operation: Int,
    completionIntent: LocalTaskCompletionIntent? = nil, clearsError: Bool = true
  ) async -> Bool {
    do {
      let snapshot = try await store.mutate(mutation)
      if let receipt = snapshot.operationDeletionReceipt {
        rememberDeletion(receipt)
      }
      apply(snapshot)
      if let intent = completionIntent {
        completionFailures.removeValue(forKey: intent.taskID)
      } else if clearsError {
        updateError(nil, operation: operation)
      }
      return true
    } catch {
      if let deletion = error as? LocalTaskDeletionError {
        retainUncertainDeletion(.task(deletion.receipt))
      } else if let deletion = error as? LocalTagDeletionError {
        retainUncertainDeletion(.tag(deletion.receipt))
      } else if let deletion = error as? LocalTaskBatchDeletionError {
        retainUncertainDeletion(.archivedTasks(deletion.receipt))
      }
      let failureMessage = message(for: error)
      // Verification can fail after replacement. Reload the real state instead
      // of rolling back a file or presenting an unconfirmed in-memory result.
      if let snapshot = try? await store.load() { apply(snapshot) }
      if let intent = completionIntent {
        completionFailures[intent.taskID] = LocalTaskCompletionFailure(
          taskID: intent.taskID, completed: intent.completed, repeatsDaily: intent.repeatsDaily,
          completedAt: intent.completedAt, message: failureMessage)
      } else {
        updateError(failureMessage, operation: operation)
      }
      return false
    }
  }

  private func apply(_ snapshot: LocalTaskSnapshot) {
    guard appliedObservation.map({ snapshot.observedAt >= $0 }) ?? true else { return }
    appliedObservation = snapshot.observedAt
    document = snapshot.document
    // If a deletion committed but verification failed, a confirmed subsequent
    // read establishes that Undo is safe. Keep uncertain receipts if reads fail.
    for receipt in uncertainDeletions.values {
      guard snapshot.observedAt >= receipt.deletedAt else { continue }
      if receipt.targetIsAbsent(in: snapshot.document) {
        rememberDeletion(receipt)
        uncertainDeletions.removeValue(forKey: receipt.id)
      } else if receipt.isUnchanged(in: snapshot.document) {
        uncertainDeletions.removeValue(forKey: receipt.id)
      }
    }
  }

  private func beginSaving() {
    activeSaves += 1
    isSaving = true
  }

  private func endSaving() {
    activeSaves -= 1
    isSaving = activeSaves > 0
  }

  private func message(for error: Error) -> String {
    (error as? LocalTaskDeletionError)?.cause.localizedDescription
      ?? (error as? LocalTagDeletionError)?.cause.localizedDescription
      ?? (error as? LocalTaskBatchDeletionError)?.cause.localizedDescription
      ?? (error as? LocalTaskStoreError)?.localizedDescription
      ?? (error as? TaskCompletionLogError)?.localizedDescription
      ?? PulseLocalization.string(
        "Pulse could not save or read your tasks. Check access and try again.")
  }

  private func nextOperation() -> Int {
    issuedOperation += 1
    return issuedOperation
  }

  private func updateError(_ message: String?, operation: Int) {
    guard operation >= errorOperation else { return }
    errorOperation = operation
    errorMessage = message
  }
}

/// What the user asked for, independent of which store mutation carried it.
private struct LocalTaskCompletionIntent: Sendable {
  let taskID: UUID
  let completed: Bool
  let repeatsDaily: Bool
  let completedAt: Date
}
