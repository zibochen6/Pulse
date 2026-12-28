import Foundation

/// Serial actor owning all daily-note reads, atomic writes, and the local index
/// mapping task completion keys to the exact diary file and day heading.
actor TaskDiaryLogStore {
  static var defaultIndexURL: URL {
    LocalTaskStore.defaultFileURL.deletingLastPathComponent()
      .appendingPathComponent("daily-diary-log-index.json")
  }

  private let indexURL: URL
  private var cachedIndex: TaskDiaryLogIndex?

  init(indexURL: URL = TaskDiaryLogStore.defaultIndexURL) {
    self.indexURL = indexURL
  }

  func record(
    _ entry: TaskDiaryLogEntry, in vaultURL: URL, pathTemplate: TaskDiaryLogPathTemplate
  ) throws {
    guard let relativePath = pathTemplate.relativePath(forDay: entry.day),
      let fileURL = pathTemplate.resolveURL(forDay: entry.day, in: vaultURL)
    else {
      throw TaskDiaryLogError.invalidPathTemplate
    }

    var index = try loadIndex()
    if let previous = index.entries[entry.key] {
      let previousRelative =
        previous.relativePath ?? pathTemplate.relativePath(forDay: previous.day)
      if let previousRelative, previousRelative != relativePath {
        try removeFromRelativePath(key: entry.key, relativePath: previousRelative, in: vaultURL)
      }
    }

    try verifyIntermediate(for: fileURL, below: vaultURL)
    let existing = try readTextIfPresent(fileURL)
    let updated = TaskDiaryLogMarkdown.upsert(
      entry, in: existing, isDailySingleFile: pathTemplate.isDailySingleFile)
    if updated != existing {
      try writeVerified(
        Data(updated.utf8), to: fileURL, creatingDirectory: fileURL.deletingLastPathComponent())
    }

    let nextRecord = TaskDiaryLogIndexRecord(
      day: entry.day, title: entry.title, relativePath: relativePath)
    if index.entries[entry.key] != nextRecord {
      index.entries[entry.key] = nextRecord
      try saveIndex(index)
    }
  }

  func remove(
    key: String, fallbackDay: String?, in vaultURL: URL, pathTemplate: TaskDiaryLogPathTemplate
  ) throws {
    var index = try loadIndex()
    var relativePaths: [String] = []
    if let recorded = index.entries[key] {
      let path = recorded.relativePath ?? pathTemplate.relativePath(forDay: recorded.day)
      if let path, !relativePaths.contains(path) { relativePaths.append(path) }
    }
    if let fallbackDay, let fallbackPath = pathTemplate.relativePath(forDay: fallbackDay),
      !relativePaths.contains(fallbackPath)
    {
      relativePaths.append(fallbackPath)
    }
    for relativePath in relativePaths {
      try removeFromRelativePath(key: key, relativePath: relativePath, in: vaultURL)
    }
    if index.entries.removeValue(forKey: key) != nil {
      try saveIndex(index)
    }
  }

  func updateIfLogged(
    key: String, title: String, in vaultURL: URL, pathTemplate: TaskDiaryLogPathTemplate
  ) throws {
    var index = try loadIndex()
    guard let existing = index.entries[key], existing.title != title else { return }
    let relativePath = existing.relativePath ?? pathTemplate.relativePath(forDay: existing.day)
    guard let relativePath,
      let fileURL = resolveRelativePath(relativePath, in: vaultURL)
    else { return }

    try verifyIntermediate(for: fileURL, below: vaultURL)
    if let raw = try readTextIfPresent(fileURL),
      raw.contains(TaskDiaryLogMarkdown.marker(for: key))
    {
      let entry = TaskDiaryLogEntry(key: key, day: existing.day, time: "00:00", title: title)
      let updated = TaskDiaryLogMarkdown.upsert(
        entry, in: raw, isDailySingleFile: pathTemplate.isDailySingleFile)
      if updated != raw {
        try writeVerified(
          Data(updated.utf8), to: fileURL, creatingDirectory: fileURL.deletingLastPathComponent())
      }
    }

    index.entries[key] = TaskDiaryLogIndexRecord(
      day: existing.day, title: title, relativePath: relativePath)
    try saveIndex(index)
  }

  func reconcileTodaySnapshot(
    day: String, tasks: [TodayBridgeTask], completedAt: Date, in vaultURL: URL,
    pathTemplate: TaskDiaryLogPathTemplate
  ) throws {
    guard let relativePath = pathTemplate.relativePath(forDay: day),
      let fileURL = pathTemplate.resolveURL(forDay: day, in: vaultURL)
    else {
      throw TaskDiaryLogError.invalidPathTemplate
    }

    var index = try loadIndex()
    let time = TaskCompletionLogEntry.timeString(for: completedAt)
    var indexDirty = false
    try verifyIntermediate(for: fileURL, below: vaultURL)
    var currentMarkdown = try readTextIfPresent(fileURL)
    var markdownDirty = false

    for task in tasks where !task.isPending {
      let key = TaskCompletionLogEntryKey.today(taskID: task.id, source: task.source, day: day)
      if task.completed {
        if let existing = index.entries[key] {
          if existing.title != task.title {
            if let raw = currentMarkdown,
              raw.contains(TaskDiaryLogMarkdown.marker(for: key))
            {
              let entry = TaskDiaryLogEntry(
                key: key, day: existing.day, time: time, title: task.title)
              let updated = TaskDiaryLogMarkdown.upsert(
                entry, in: raw, isDailySingleFile: pathTemplate.isDailySingleFile)
              if updated != raw {
                currentMarkdown = updated
                markdownDirty = true
              }
            }
            index.entries[key] = TaskDiaryLogIndexRecord(
              day: existing.day, title: task.title,
              relativePath: existing.relativePath ?? relativePath)
            indexDirty = true
          }
        } else {
          let entry = TaskDiaryLogEntry(key: key, day: day, time: time, title: task.title)
          let updated = TaskDiaryLogMarkdown.upsert(
            entry, in: currentMarkdown, isDailySingleFile: pathTemplate.isDailySingleFile)
          if updated != currentMarkdown {
            currentMarkdown = updated
            markdownDirty = true
          }
          index.entries[key] = TaskDiaryLogIndexRecord(
            day: day, title: task.title, relativePath: relativePath)
          indexDirty = true
        }
      } else if let existing = index.entries[key] {
        let recordedPath = existing.relativePath ?? relativePath
        if recordedPath == relativePath {
          if let raw = currentMarkdown,
            let updated = TaskDiaryLogMarkdown.remove(key: key, in: raw)
          {
            currentMarkdown = updated
            markdownDirty = true
          }
        } else {
          try removeFromRelativePath(key: key, relativePath: recordedPath, in: vaultURL)
        }
        index.entries.removeValue(forKey: key)
        indexDirty = true
      }
    }

    if markdownDirty, let currentMarkdown {
      try writeVerified(
        Data(currentMarkdown.utf8), to: fileURL,
        creatingDirectory: fileURL.deletingLastPathComponent())
    }
    if indexDirty {
      try saveIndex(index)
    }
  }

  /// Ensures each entry exists in its diary note without rewriting entries that
  /// are already present (preserving their original completion day and time).
  func ensureLogged(
    _ entries: [TaskDiaryLogEntry], in vaultURL: URL, pathTemplate: TaskDiaryLogPathTemplate
  ) throws {
    guard !entries.isEmpty else { return }
    var index = try loadIndex()
    var indexDirty = false
    var markdownByPath: [String: String?] = [:]
    var dirtyPaths = Set<String>()

    for entry in entries {
      let existingRecord = index.entries[entry.key]
      let targetDay = existingRecord?.day ?? entry.day
      guard let relativePath =
        existingRecord?.relativePath ?? pathTemplate.relativePath(forDay: targetDay),
        let fileURL = resolveRelativePath(relativePath, in: vaultURL)
      else {
        throw TaskDiaryLogError.invalidPathTemplate
      }

      let current: String?
      if let cached = markdownByPath[relativePath] {
        current = cached
      } else {
        try verifyIntermediate(for: fileURL, below: vaultURL)
        let loaded = try readTextIfPresent(fileURL)
        markdownByPath[relativePath] = loaded
        current = loaded
      }

      let token = TaskDiaryLogMarkdown.marker(for: entry.key)
      if existingRecord != nil, let current, current.contains(token) {
        continue
      }

      let effectiveEntry = TaskDiaryLogEntry(
        key: entry.key, day: targetDay, time: entry.time, title: entry.title)
      let updated = TaskDiaryLogMarkdown.upsert(
        effectiveEntry, in: current, isDailySingleFile: pathTemplate.isDailySingleFile)
      if updated != current {
        markdownByPath[relativePath] = updated
        dirtyPaths.insert(relativePath)
      }
      let nextRecord = TaskDiaryLogIndexRecord(
        day: effectiveEntry.day, title: effectiveEntry.title, relativePath: relativePath)
      if existingRecord != nextRecord {
        index.entries[entry.key] = nextRecord
        indexDirty = true
      }
    }

    for relativePath in dirtyPaths.sorted() {
      guard let content = markdownByPath[relativePath] ?? nil,
        let fileURL = resolveRelativePath(relativePath, in: vaultURL)
      else { continue }
      try writeVerified(
        Data(content.utf8), to: fileURL, creatingDirectory: fileURL.deletingLastPathComponent())
    }
    if indexDirty {
      try saveIndex(index)
    }
  }

  private func removeFromRelativePath(key: String, relativePath: String, in vaultURL: URL) throws {
    guard let fileURL = resolveRelativePath(relativePath, in: vaultURL) else { return }
    try verifyIntermediate(for: fileURL, below: vaultURL)
    guard let raw = try readTextIfPresent(fileURL),
      let updated = TaskDiaryLogMarkdown.remove(key: key, in: raw)
    else { return }
    try writeVerified(
      Data(updated.utf8), to: fileURL, creatingDirectory: fileURL.deletingLastPathComponent())
  }

  private func resolveRelativePath(_ relativePath: String, in vaultURL: URL) -> URL? {
    guard !relativePath.isEmpty, !relativePath.hasPrefix("/"), !relativePath.contains("\\") else {
      return nil
    }
    let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false)
      .map(String.init)
    guard !segments.isEmpty,
      segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    var url = vaultURL.standardizedFileURL
    for (index, segment) in segments.enumerated() {
      url.appendPathComponent(segment, isDirectory: index < segments.count - 1)
    }
    return url
  }

  private func loadIndex() throws -> TaskDiaryLogIndex {
    if let cachedIndex { return cachedIndex }
    guard let raw = try readDataIfPresent(indexURL) else {
      let empty = TaskDiaryLogIndex()
      cachedIndex = empty
      return empty
    }
    let decoded = (try? JSONDecoder().decode(TaskDiaryLogIndex.self, from: raw))
      ?? TaskDiaryLogIndex()
    cachedIndex = decoded
    return decoded
  }

  private func saveIndex(_ index: TaskDiaryLogIndex) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let bytes = try encoder.encode(index)
    try writeVerified(
      bytes, to: indexURL, creatingDirectory: indexURL.deletingLastPathComponent())
    cachedIndex = index
  }

  private func verifyIntermediate(for fileURL: URL, below vaultURL: URL) throws {
    try mapIO { try TaskMarkdownFileIO.verifyIntermediateDirectories(for: fileURL, below: vaultURL) }
  }

  private func readTextIfPresent(_ url: URL) throws -> String? {
    try mapIO { try TaskMarkdownFileIO.readTextIfPresent(url) }
  }

  private func readDataIfPresent(_ url: URL) throws -> Data? {
    try mapIO { try TaskMarkdownFileIO.readDataIfPresent(url) }
  }

  private func writeVerified(_ data: Data, to url: URL, creatingDirectory directory: URL) throws {
    try mapIO { try TaskMarkdownFileIO.writeVerified(data, to: url, creatingDirectory: directory) }
  }

  private func mapIO<T>(_ operation: () throws -> T) throws -> T {
    do {
      return try operation()
    } catch let failure as TaskMarkdownFileIO.Failure {
      switch failure {
      case .symlinkRejected: throw TaskDiaryLogError.symlinkRejected
      case .writeFailed: throw TaskDiaryLogError.writeFailed
      case .verificationFailed: throw TaskDiaryLogError.verificationFailed
      }
    }
  }
}
