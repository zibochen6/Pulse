import Foundation

enum TaskDiaryLogError: LocalizedError, Equatable {
  case symlinkRejected
  case writeFailed
  case verificationFailed
  case invalidPathTemplate
  case loggingDisabled
  case vaultNotConfigured

  var errorDescription: String? {
    switch self {
    case .symlinkRejected:
      PulseLocalization.string("Pulse refused to write the daily note through a symbolic link.")
    case .writeFailed:
      PulseLocalization.string("Pulse could not save the daily note. Check folder access.")
    case .verificationFailed:
      PulseLocalization.string("Pulse could not verify the saved daily note.")
    case .invalidPathTemplate:
      PulseLocalization.string(
        "Enter a relative .md path using {YYYY}, {MM}, or {DD} placeholders.")
    case .loggingDisabled:
      PulseLocalization.string(
        "Enable “Daily Note Completion Sync” in Settings → Tasks before archiving.")
    case .vaultNotConfigured:
      PulseLocalization.string(
        "Connect an Obsidian vault in Settings → Tasks before archiving.")
    }
  }
}

struct TaskDiaryLogPathTemplate: Equatable, Sendable {
  static let defaultRaw = "Daily/{YYYY}/{YYYY-MM}.md"

  let raw: String

  init?(validating raw: String) {
    guard let normalized = Self.normalized(raw) else { return nil }
    self.raw = normalized
  }

  static var `default`: TaskDiaryLogPathTemplate {
    TaskDiaryLogPathTemplate(validating: defaultRaw)!
  }

  var isDailySingleFile: Bool {
    relativePath(forDay: "2026-12-29") != relativePath(forDay: "2026-12-30")
  }

  func relativePath(forDay day: String) -> String? {
    guard day.count == 10 else { return nil }
    let chars = Array(day)
    guard chars[4] == "-", chars[7] == "-" else { return nil }
    let year = String(chars[0..<4])
    let month = String(chars[5..<7])
    let dayPart = String(chars[8..<10])
    guard year.allSatisfy({ $0.isASCII && $0.isNumber }),
      month.allSatisfy({ $0.isASCII && $0.isNumber }),
      dayPart.allSatisfy({ $0.isASCII && $0.isNumber })
    else { return nil }
    let substituted = raw
      .replacingOccurrences(of: "{YYYY-MM-DD}", with: day)
      .replacingOccurrences(of: "{YYYY-MM}", with: "\(year)-\(month)")
      .replacingOccurrences(of: "{YYYY}", with: year)
      .replacingOccurrences(of: "{MM}", with: month)
      .replacingOccurrences(of: "{DD}", with: dayPart)
    guard !substituted.contains("{"), !substituted.contains("}"),
      Self.isSafeRelativeMarkdownPath(substituted)
    else { return nil }
    return substituted
  }

  func resolveURL(forDay day: String, in vaultURL: URL) -> URL? {
    guard let relative = relativePath(forDay: day) else { return nil }
    var url = vaultURL.standardizedFileURL
    let segments = relative.split(separator: "/").map(String.init)
    for (index, segment) in segments.enumerated() {
      url.appendPathComponent(segment, isDirectory: index < segments.count - 1)
    }
    return url
  }

  static func normalized(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !trimmed.contains("\\") else { return nil }
    let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    guard !segments.isEmpty,
      segments.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
    else { return nil }
    let joined = segments.joined(separator: "/")
    guard joined.lowercased().hasSuffix(".md") else { return nil }
    let probe = TaskDiaryLogPathTemplate(unchecked: joined)
    guard let dec = probe.relativePath(forDay: "2026-12-29"),
      let jan = probe.relativePath(forDay: "2027-01-02"),
      dec != jan
    else { return nil }
    return joined
  }

  private init(unchecked raw: String) {
    self.raw = raw
  }

  private static func isSafeRelativeMarkdownPath(_ path: String) -> Bool {
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"),
      path.lowercased().hasSuffix(".md")
    else { return false }
    let segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    return !segments.isEmpty && segments.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
  }
}

struct TaskDiaryLogEntry: Equatable, Sendable {
  let key: String
  /// Gregorian `YYYY-MM-DD` in the user's local calendar.
  let day: String
  /// Local `HH:mm` string recorded when the task was completed.
  let time: String
  let title: String
}

struct TaskDiaryLogIndexRecord: Codable, Equatable, Sendable {
  var day: String
  var title: String
  var relativePath: String?
}

struct TaskDiaryLogIndex: Codable, Equatable, Sendable {
  static let currentVersion = 1
  var version: Int = Self.currentVersion
  var entries: [String: TaskDiaryLogIndexRecord] = [:]
}

/// Lossless Markdown editor for Obsidian daily notes (monthly `Daily/YYYY/YYYY-MM.md`
/// or single-day files). Writes completed tasks directly under `## YYYY-MM-DD`
/// as `- ✅ ~~title~~ `HH:mm` <!-- pulse-diary:... -->` with no tag/group heading,
/// preserving surrounding frontmatter, prose, line endings, and blank lines.
enum TaskDiaryLogMarkdown {
  private static let markerPrefix = "<!-- pulse-diary:"

  static func marker(for key: String) -> String {
    "\(markerPrefix)\(key) -->"
  }

  static func sanitize(_ text: String) -> String {
    let collapsed = text
      .components(separatedBy: .newlines)
      .joined(separator: " ")
      .replacingOccurrences(of: "-->", with: "—>")
      .replacingOccurrences(of: "~~", with: "∼∼")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return collapsed.isEmpty ? "Untitled" : collapsed
  }

  static func formatLine(title: String, time: String, key: String) -> String {
    "- ✅ ~~\(sanitize(title))~~ `\(time)` \(marker(for: key))"
  }

  static func isManagedLine(_ line: String) -> Bool {
    line.contains(markerPrefix)
  }

  static func extractTime(from line: String) -> String? {
    guard let markerRange = line.range(of: markerPrefix) else { return nil }
    let prefix = line[..<markerRange.lowerBound].trimmingCharacters(in: .whitespaces)
    guard prefix.hasSuffix("`"),
      let openTick = prefix.dropLast().lastIndex(of: "`")
    else { return nil }
    let candidate = String(
      prefix[prefix.index(after: openTick)..<prefix.index(before: prefix.endIndex)])
    let parts = candidate.split(separator: ":")
    guard parts.count == 2,
      parts[0].count == 2, parts[1].count == 2,
      let hour = Int(parts[0]), let minute = Int(parts[1]),
      (0...23).contains(hour), (0...59).contains(minute)
    else { return nil }
    return candidate
  }

  /// Matches `## YYYY-MM-DD` or `## YYYY-MM-DD <suffix>` (such as weekday labels).
  static func dateFromHeading(_ line: String) -> String? {
    guard line.hasPrefix("##") else { return nil }
    var index = line.index(line.startIndex, offsetBy: 2)
    guard index < line.endIndex, line[index] == " " || line[index] == "\t" else { return nil }
    while index < line.endIndex && (line[index] == " " || line[index] == "\t") {
      index = line.index(after: index)
    }
    let remainder = line[index...]
    guard remainder.count >= 10 else { return nil }
    let candidate = String(remainder.prefix(10))
    guard isDayString(candidate) else { return nil }
    if remainder.count == 10 { return candidate }
    let after = remainder[remainder.index(remainder.startIndex, offsetBy: 10)]
    return after == " " || after == "\t" ? candidate : nil
  }

  static func upsert(
    _ entry: TaskDiaryLogEntry, in existingMarkdown: String?, isDailySingleFile: Bool = false
  ) -> String {
    let raw = existingMarkdown ?? ""
    if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      let header = isDailySingleFile ? "# \(entry.day)" : "# \(String(entry.day.prefix(7)))"
      let line = formatLine(title: entry.title, time: entry.time, key: entry.key)
      return "\(header)\n\n## \(entry.day)\n\n\(line)\n"
    }

    let usesCRLF = raw.contains("\r\n")
    let newline = usesCRLF ? "\r\n" : "\n"
    var (lines, hadTrailingNewline) = splitLines(raw)
    let token = marker(for: entry.key)
    var timeToUse = entry.time

    if let matchIndex = lines.firstIndex(where: { $0.contains(token) }) {
      timeToUse = extractTime(from: lines[matchIndex]) ?? entry.time
      let enclosingDay = enclosingDayDate(at: matchIndex, in: lines)
      let updatedLine = formatLine(title: entry.title, time: timeToUse, key: entry.key)
      if enclosingDay == entry.day {
        lines[matchIndex] = updatedLine
        return joinLines(lines, newline: newline, trailingNewline: hadTrailingNewline)
      }
      lines = removeAndPrune(marker: token, in: lines)
    }

    let newLine = formatLine(title: entry.title, time: timeToUse, key: entry.key)
    hadTrailingNewline = true

    if let dayIndex = lines.firstIndex(where: { dateFromHeading($0) == entry.day }) {
      let dayEnd = daySectionEnd(after: dayIndex, in: lines)
      var insertAt = dayEnd
      while insertAt > dayIndex + 1 && isBlank(lines[insertAt - 1]) {
        insertAt -= 1
      }
      var block: [String] = []
      if insertAt == dayIndex + 1 {
        block.append("")
      } else if !isManagedLine(lines[insertAt - 1]) {
        block.append("")
      }
      block.append(newLine)
      if insertAt < lines.count && !isBlank(lines[insertAt]) {
        block.append("")
      }
      lines.insert(contentsOf: block, at: insertAt)
    } else if let laterIndex = firstLaterDayHeadingIndex(after: entry.day, in: lines) {
      var insertAt = laterIndex
      while insertAt > 0 && isBlank(lines[insertAt - 1]) {
        insertAt -= 1
      }
      var block: [String] = []
      if insertAt > 0 { block.append("") }
      block.append("## \(entry.day)")
      block.append("")
      block.append(newLine)
      block.append("")
      lines.insert(contentsOf: block, at: insertAt)
    } else {
      while let last = lines.last, isBlank(last) {
        lines.removeLast()
      }
      if !lines.isEmpty { lines.append("") }
      lines.append("## \(entry.day)")
      lines.append("")
      lines.append(newLine)
    }

    return joinLines(lines, newline: newline, trailingNewline: hadTrailingNewline)
  }

  /// Returns `nil` when the marker is absent so callers avoid rewriting untouched files.
  static func remove(key: String, in existingMarkdown: String) -> String? {
    let token = marker(for: key)
    guard existingMarkdown.contains(token) else { return nil }
    let usesCRLF = existingMarkdown.contains("\r\n")
    let newline = usesCRLF ? "\r\n" : "\n"
    let (lines, hadTrailingNewline) = splitLines(existingMarkdown)
    let updated = removeAndPrune(marker: token, in: lines)
    return joinLines(updated, newline: newline, trailingNewline: hadTrailingNewline)
  }

  private static func removeAndPrune(marker token: String, in originalLines: [String]) -> [String] {
    var lines = originalLines
    var affectedDays = Set<String>()
    var index = 0
    while index < lines.count {
      if lines[index].contains(token) {
        if let day = enclosingDayDate(at: index, in: lines) {
          affectedDays.insert(day)
        }
        lines.remove(at: index)
      } else {
        index += 1
      }
    }

    for day in affectedDays {
      var cursor = 0
      while cursor < lines.count {
        guard dateFromHeading(lines[cursor]) == day else {
          cursor += 1
          continue
        }
        let end = daySectionEnd(after: cursor, in: lines)
        let hasContent = (cursor + 1..<end).contains { !isBlank(lines[$0]) }
        if !hasContent {
          var removeStart = cursor
          while removeStart > 0 && isBlank(lines[removeStart - 1]) {
            removeStart -= 1
          }
          // Keep one blank separator when content both precedes and follows.
          if removeStart > 0 && end < lines.count {
            lines.replaceSubrange(removeStart..<end, with: [""])
            cursor = removeStart + 1
          } else {
            lines.removeSubrange(removeStart..<end)
            cursor = removeStart
          }
        } else {
          // Collapse only extra trailing blank lines left by the removed item.
          var trimEnd = end
          while trimEnd > cursor + 1 && isBlank(lines[trimEnd - 1]) {
            trimEnd -= 1
          }
          if end < lines.count {
            lines.replaceSubrange(trimEnd..<end, with: [""])
          } else {
            lines.removeSubrange(trimEnd..<end)
          }
          cursor += 1
        }
      }
    }

    while let last = lines.last, isBlank(last) {
      lines.removeLast()
    }
    return lines
  }

  private static func splitLines(_ raw: String) -> ([String], Bool) {
    let normalized = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let hadTrailingNewline = normalized.hasSuffix("\n")
    var lines = normalized.components(separatedBy: "\n")
    if hadTrailingNewline, lines.last == "" {
      lines.removeLast()
    }
    return (lines, hadTrailingNewline)
  }

  private static func joinLines(_ lines: [String], newline: String, trailingNewline: Bool)
    -> String
  {
    guard !lines.isEmpty else { return "" }
    return lines.joined(separator: newline) + (trailingNewline ? newline : "")
  }

  private static func firstLaterDayHeadingIndex(after day: String, in lines: [String]) -> Int? {
    for (index, line) in lines.enumerated() {
      if let headingDay = dateFromHeading(line), headingDay > day {
        return index
      }
    }
    return nil
  }

  private static func daySectionEnd(after headingIndex: Int, in lines: [String]) -> Int {
    var cursor = headingIndex + 1
    while cursor < lines.count {
      if let level = headingLevel(lines[cursor]), level <= 2 {
        return cursor
      }
      cursor += 1
    }
    return lines.count
  }

  private static func enclosingDayDate(at index: Int, in lines: [String]) -> String? {
    guard index > 0 else { return nil }
    for cursor in stride(from: index - 1, through: 0, by: -1) {
      guard let level = headingLevel(lines[cursor]) else { continue }
      if level == 2 { return dateFromHeading(lines[cursor]) }
      if level < 2 { return nil }
    }
    return nil
  }

  private static func headingLevel(_ line: String) -> Int? {
    var count = 0
    for character in line {
      if character == "#" {
        count += 1
      } else {
        break
      }
    }
    guard (1...6).contains(count) else { return nil }
    let remainder = line.dropFirst(count)
    guard remainder.first == " " || remainder.first == "\t" else { return nil }
    return count
  }

  private static func isBlank(_ line: String) -> Bool {
    line.trimmingCharacters(in: .whitespaces).isEmpty
  }

  private static func isDayString(_ value: String) -> Bool {
    guard value.count == 10 else { return false }
    let chars = Array(value)
    guard chars[4] == "-", chars[7] == "-" else { return false }
    return value.enumerated().allSatisfy { offset, char in
      offset == 4 || offset == 7 || (char.isASCII && char.isNumber)
    }
  }
}
