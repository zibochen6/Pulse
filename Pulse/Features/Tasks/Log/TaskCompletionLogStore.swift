import Darwin
import Foundation

enum TaskCompletionLogError: LocalizedError, Equatable {
  case symlinkRejected
  case writeFailed
  case verificationFailed
  case loggingDisabled
  case folderNotConfigured

  var errorDescription: String? {
    switch self {
    case .symlinkRejected:
      PulseLocalization.string(
        "Pulse refused to write the task review log through a symbolic link.")
    case .writeFailed:
      PulseLocalization.string("Pulse could not save the task review log. Check folder access.")
    case .verificationFailed:
      PulseLocalization.string("Pulse could not verify the saved task review log.")
    case .loggingDisabled:
      PulseLocalization.string(
        "Enable “Completed Task Review Log” in Settings → Tasks before archiving.")
    case .folderNotConfigured:
      PulseLocalization.string(
        "Choose a review log folder in Settings → Tasks before archiving.")
    }
  }
}

/// Serial actor owning all Markdown review-log reads, atomic writes, and the
/// lightweight local index used to locate entries across day/month boundaries.
actor TaskCompletionLogStore {
  static var defaultIndexURL: URL {
    LocalTaskStore.defaultFileURL.deletingLastPathComponent()
      .appendingPathComponent("completion-log-index.json")
  }

  private let indexURL: URL
  private var cachedIndex: TaskCompletionLogIndex?

  init(indexURL: URL = TaskCompletionLogStore.defaultIndexURL) {
    self.indexURL = indexURL
  }

  /// Ensures each entry exists in its monthly review file without rewriting
  /// entries that are already present (preserving original completion day/time).
  func ensureLogged(_ entries: [TaskCompletionLogEntry], in directory: URL) throws {
    guard !entries.isEmpty else { return }
    var index = try loadIndex()
    var indexDirty = false
    var markdownByMonth: [String: String?] = [:]
    var dirtyMonths = Set<String>()

    for entry in entries {
      let existingRecord = index.entries[entry.key]
      let targetMonth = existingRecord.map { String($0.day.prefix(7)) } ?? entry.month
      let current: String?
      if let cached = markdownByMonth[targetMonth] {
        current = cached
      } else {
        let loaded = try readTextIfPresent(monthFileURL(month: targetMonth, in: directory))
        markdownByMonth[targetMonth] = loaded
        current = loaded
      }

      let marker = TaskCompletionLogMarkdown.marker(for: entry.key)
      if existingRecord != nil, let current, current.contains(marker) {
        continue
      }

      let effectiveEntry =
        existingRecord.map {
          TaskCompletionLogEntry(
            key: entry.key, day: $0.day, time: entry.time, groupName: entry.groupName,
            title: entry.title)
        } ?? entry
      let updated = TaskCompletionLogMarkdown.upsert(
        effectiveEntry, in: current, month: targetMonth)
      if updated != current {
        markdownByMonth[targetMonth] = updated
        dirtyMonths.insert(targetMonth)
      }
      let nextRecord = TaskCompletionLogIndexRecord(
        day: effectiveEntry.day, groupName: effectiveEntry.groupName, title: effectiveEntry.title)
      if existingRecord != nextRecord {
        index.entries[entry.key] = nextRecord
        indexDirty = true
      }
    }

    for month in dirtyMonths.sorted() {
      if let content = markdownByMonth[month] ?? nil {
        try writeVerified(
          Data(content.utf8), to: monthFileURL(month: month, in: directory),
          creatingDirectory: directory)
      }
    }
    if indexDirty {
      try saveIndex(index)
    }
  }

  func record(_ entry: TaskCompletionLogEntry, in directory: URL) throws {
    var index = try loadIndex()
    if let previous = index.entries[entry.key] {
      let previousMonth = String(previous.day.prefix(7))
      if previousMonth != entry.month {
        try removeFromMonth(key: entry.key, month: previousMonth, in: directory)
      }
    }

    let fileURL = monthFileURL(month: entry.month, in: directory)
    let existing = try readTextIfPresent(fileURL)
    let updated = TaskCompletionLogMarkdown.upsert(entry, in: existing, month: entry.month)
    if updated != existing {
      try writeVerified(Data(updated.utf8), to: fileURL, creatingDirectory: directory)
    }

    let record = TaskCompletionLogIndexRecord(
      day: entry.day, groupName: entry.groupName, title: entry.title)
    if index.entries[entry.key] != record {
      index.entries[entry.key] = record
      try saveIndex(index)
    }
  }

  func remove(key: String, fallbackDay: String?, in directory: URL) throws {
    var index = try loadIndex()
    var months: [String] = []
    if let recorded = index.entries[key] {
      months.append(String(recorded.day.prefix(7)))
    }
    if let fallbackDay {
      let month = String(fallbackDay.prefix(7))
      if month.count == 7 && !months.contains(month) { months.append(month) }
    }
    for month in months {
      try removeFromMonth(key: key, month: month, in: directory)
    }
    if index.entries.removeValue(forKey: key) != nil {
      try saveIndex(index)
    }
  }

  func updateIfLogged(key: String, title: String, groupName: String, in directory: URL) throws {
    var index = try loadIndex()
    guard let existing = index.entries[key] else { return }
    guard existing.title != title || existing.groupName != groupName else { return }

    let month = String(existing.day.prefix(7))
    let fileURL = monthFileURL(month: month, in: directory)
    if let raw = try readTextIfPresent(fileURL),
      raw.contains(TaskCompletionLogMarkdown.marker(for: key))
    {
      let entry = TaskCompletionLogEntry(
        key: key, day: existing.day, time: "00:00", groupName: groupName, title: title)
      let updated = TaskCompletionLogMarkdown.upsert(entry, in: raw, month: month)
      if updated != raw {
        try writeVerified(Data(updated.utf8), to: fileURL, creatingDirectory: directory)
      }
    }

    index.entries[key] = TaskCompletionLogIndexRecord(
      day: existing.day, groupName: groupName, title: title)
    try saveIndex(index)
  }

  func reconcileTodaySnapshot(
    day: String, tasks: [TodayBridgeTask], groupName: String, completedAt: Date, in directory: URL
  ) throws {
    var index = try loadIndex()
    let time = TaskCompletionLogEntry.timeString(for: completedAt)
    var indexDirty = false
    let month = String(day.prefix(7))
    let fileURL = monthFileURL(month: month, in: directory)
    var currentMarkdown = try readTextIfPresent(fileURL)
    var markdownDirty = false

    for task in tasks where !task.isPending {
      let key = TaskCompletionLogEntryKey.today(taskID: task.id, source: task.source, day: day)
      if task.completed {
        if let existing = index.entries[key] {
          if existing.title != task.title || existing.groupName != groupName {
            if let raw = currentMarkdown,
              raw.contains(TaskCompletionLogMarkdown.marker(for: key))
            {
              let entry = TaskCompletionLogEntry(
                key: key, day: existing.day, time: time, groupName: groupName, title: task.title)
              let updated = TaskCompletionLogMarkdown.upsert(entry, in: raw, month: month)
              if updated != raw {
                currentMarkdown = updated
                markdownDirty = true
              }
            }
            index.entries[key] = TaskCompletionLogIndexRecord(
              day: existing.day, groupName: groupName, title: task.title)
            indexDirty = true
          }
        } else {
          let entry = TaskCompletionLogEntry(
            key: key, day: day, time: time, groupName: groupName, title: task.title)
          let updated = TaskCompletionLogMarkdown.upsert(entry, in: currentMarkdown, month: month)
          if updated != currentMarkdown {
            currentMarkdown = updated
            markdownDirty = true
          }
          index.entries[key] = TaskCompletionLogIndexRecord(
            day: day, groupName: groupName, title: task.title)
          indexDirty = true
        }
      } else if index.entries[key] != nil {
        if let raw = currentMarkdown,
          let updated = TaskCompletionLogMarkdown.remove(key: key, in: raw)
        {
          currentMarkdown = updated
          markdownDirty = true
        }
        index.entries.removeValue(forKey: key)
        indexDirty = true
      }
    }

    if markdownDirty, let currentMarkdown {
      try writeVerified(Data(currentMarkdown.utf8), to: fileURL, creatingDirectory: directory)
    }
    if indexDirty {
      try saveIndex(index)
    }
  }

  private func removeFromMonth(key: String, month: String, in directory: URL) throws {
    let fileURL = monthFileURL(month: month, in: directory)
    guard let raw = try readTextIfPresent(fileURL),
      let updated = TaskCompletionLogMarkdown.remove(key: key, in: raw)
    else { return }
    try writeVerified(Data(updated.utf8), to: fileURL, creatingDirectory: directory)
  }

  private func monthFileURL(month: String, in directory: URL) -> URL {
    directory.appendingPathComponent("\(month).md", isDirectory: false)
  }

  private func loadIndex() throws -> TaskCompletionLogIndex {
    if let cachedIndex { return cachedIndex }
    guard let raw = try readDataIfPresent(indexURL) else {
      let empty = TaskCompletionLogIndex()
      cachedIndex = empty
      return empty
    }
    let decoded = (try? JSONDecoder().decode(TaskCompletionLogIndex.self, from: raw))
      ?? TaskCompletionLogIndex()
    cachedIndex = decoded
    return decoded
  }

  private func saveIndex(_ index: TaskCompletionLogIndex) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes = try encoder.encode(index)
    try writeVerified(
      bytes, to: indexURL, creatingDirectory: indexURL.deletingLastPathComponent())
    cachedIndex = index
  }

  private func readTextIfPresent(_ url: URL) throws -> String? {
    guard let data = try readDataIfPresent(url) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  private func readDataIfPresent(_ url: URL) throws -> Data? {
    try verifyRegularOrMissing(url)
    do {
      return try Data(contentsOf: url)
    } catch {
      let nsError = error as NSError
      if nsError.domain == NSCocoaErrorDomain,
        nsError.code == NSFileReadNoSuchFileError || nsError.code == NSFileNoSuchFileError
      {
        return nil
      }
      throw TaskCompletionLogError.writeFailed
    }
  }

  private func writeVerified(_ data: Data, to url: URL, creatingDirectory directory: URL) throws {
    try verifyDirectoryOrMissing(directory)
    try verifyRegularOrMissing(url)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try verifyDirectoryOrMissing(directory)
      try data.write(to: url, options: .atomic)
    } catch let error as TaskCompletionLogError {
      throw error
    } catch {
      throw TaskCompletionLogError.writeFailed
    }
    guard let reread = try? Data(contentsOf: url), reread == data else {
      throw TaskCompletionLogError.verificationFailed
    }
  }

  private func verifyRegularOrMissing(_ url: URL) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw TaskCompletionLogError.writeFailed
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
      throw TaskCompletionLogError.symlinkRejected
    }
  }

  private func verifyDirectoryOrMissing(_ url: URL) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw TaskCompletionLogError.writeFailed
    }
    guard info.st_mode & S_IFMT == S_IFDIR else {
      throw TaskCompletionLogError.symlinkRejected
    }
  }
}
