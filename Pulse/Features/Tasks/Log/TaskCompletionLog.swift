import Foundation

enum TaskCompletionLogEntryKey {
  static func local(taskID: UUID) -> String {
    "local:\(taskID.uuidString.lowercased())"
  }

  static func localRepeating(taskID: UUID, day: String) -> String {
    "local:\(taskID.uuidString.lowercased()):\(day)"
  }

  static func today(taskID: String, source: TodayBridgeSource, day: String) -> String {
    "\(source == .habit ? "habit" : "today"):\(taskID):\(day)"
  }
}

struct TaskCompletionLogEntry: Equatable, Sendable {
  let key: String
  /// Gregorian `YYYY-MM-DD` in the user's local calendar.
  let day: String
  /// Local `HH:mm` string recorded when the task was completed.
  let time: String
  let groupName: String
  let title: String

  var month: String { String(day.prefix(7)) }

  static func timeString(for date: Date) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .autoupdatingCurrent
    let components = calendar.dateComponents([.hour, .minute], from: date)
    return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
  }
}

struct TaskCompletionLogIndexRecord: Codable, Equatable, Sendable {
  var day: String
  var groupName: String
  var title: String
}

struct TaskCompletionLogIndex: Codable, Equatable, Sendable {
  static let currentVersion = 1
  var version: Int = Self.currentVersion
  var entries: [String: TaskCompletionLogIndexRecord] = [:]
}

/// Lossless Markdown editor for monthly task review logs. Only lines carrying a
/// `<!-- pulse:... -->` anchor are added, updated, or removed; surrounding
/// frontmatter, hand-written notes, and unrelated headings stay intact.
enum TaskCompletionLogMarkdown {
  static func marker(for key: String) -> String {
    "<!-- pulse:\(key) -->"
  }

  static func sanitize(_ text: String) -> String {
    let collapsed = text
      .components(separatedBy: .newlines)
      .joined(separator: " ")
      .replacingOccurrences(of: "-->", with: "—>")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return collapsed.isEmpty ? "Untitled" : collapsed
  }

  static func formatLine(title: String, time: String, key: String) -> String {
    "- [x] \(sanitize(title)) `\(time)` \(marker(for: key))"
  }

  static func extractTime(from line: String) -> String? {
    guard let markerRange = line.range(of: "<!-- pulse:") else { return nil }
    let prefix = line[..<markerRange.lowerBound].trimmingCharacters(in: .whitespaces)
    guard prefix.hasSuffix("`"),
      let openTick = prefix.dropLast().lastIndex(of: "`")
    else { return nil }
    let candidate = String(prefix[prefix.index(after: openTick)..<prefix.index(before: prefix.endIndex)])
    let parts = candidate.split(separator: ":")
    guard parts.count == 2,
      parts[0].count == 2, parts[1].count == 2,
      let hour = Int(parts[0]), let minute = Int(parts[1]),
      (0...23).contains(hour), (0...59).contains(minute)
    else { return nil }
    return candidate
  }

  static func defaultHeader(for month: String) -> String {
    "# \(PulseLocalization.format("%@ Task Review", month))"
  }

  static func upsert(_ entry: TaskCompletionLogEntry, in existingMarkdown: String?, month: String)
    -> String
  {
    let raw = existingMarkdown ?? ""
    let usesCRLF = raw.contains("\r\n")
    let newline = usesCRLF ? "\r\n" : "\n"
    var lines = splitLines(raw)
    let isBlankDocument = lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    if isBlankDocument {
      lines = [defaultHeader(for: month)]
    }

    let token = marker(for: entry.key)
    let groupTitle = sanitize(entry.groupName)
    let dayHeading = "## \(entry.day)"
    let groupHeading = "### \(groupTitle)"
    var timeToUse = entry.time

    if let matchIndex = lines.firstIndex(where: { $0.contains(token) }) {
      timeToUse = extractTime(from: lines[matchIndex]) ?? entry.time
      let enclosingDay = enclosingHeading(at: matchIndex, level: 2, in: lines)
      let enclosingGroup = enclosingHeading(at: matchIndex, level: 3, in: lines)
      let updatedLine = formatLine(title: entry.title, time: timeToUse, key: entry.key)
      if enclosingDay == dayHeading && enclosingGroup == groupHeading {
        lines[matchIndex] = updatedLine
        return joinLines(lines, newline: newline)
      }
      lines = removeAndPrune(marker: token, in: lines)
    }

    let newLine = formatLine(title: entry.title, time: timeToUse, key: entry.key)
    if let dayIndex = lines.firstIndex(where: { trimmedHeading($0, level: 2) == entry.day }) {
      let dayEnd = sectionEnd(after: dayIndex, level: 2, in: lines)
      if let groupIndex = (dayIndex + 1..<dayEnd).first(where: {
        trimmedHeading(lines[$0], level: 3) == groupTitle
      }) {
        let groupEnd = sectionEnd(after: groupIndex, level: 3, in: lines)
        var insertAt = groupEnd
        while insertAt > groupIndex + 1
          && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
        {
          insertAt -= 1
        }
        lines.insert(newLine, at: insertAt)
      } else {
        var insertAt = dayEnd
        while insertAt > dayIndex + 1
          && lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
        {
          insertAt -= 1
        }
        var block: [String] = []
        if insertAt > dayIndex + 1 && !lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty
        {
          block.append("")
        }
        block.append(groupHeading)
        block.append(newLine)
        if insertAt < lines.count && !lines[insertAt].trimmingCharacters(in: .whitespaces).isEmpty {
          block.append("")
        }
        lines.insert(contentsOf: block, at: insertAt)
      }
    } else {
      let insertAt = dayInsertionIndex(for: entry.day, in: lines)
      var block: [String] = []
      if insertAt > 0 && !lines[insertAt - 1].trimmingCharacters(in: .whitespaces).isEmpty {
        block.append("")
      }
      block.append(dayHeading)
      block.append("")
      block.append(groupHeading)
      block.append(newLine)
      if insertAt < lines.count && !lines[insertAt].trimmingCharacters(in: .whitespaces).isEmpty {
        block.append("")
      }
      lines.insert(contentsOf: block, at: insertAt)
    }

    return joinLines(lines, newline: newline)
  }

  /// Returns `nil` when the marker is absent so callers can avoid rewriting untouched files.
  static func remove(key: String, in existingMarkdown: String) -> String? {
    let token = marker(for: key)
    guard existingMarkdown.contains(token) else { return nil }
    let usesCRLF = existingMarkdown.contains("\r\n")
    let newline = usesCRLF ? "\r\n" : "\n"
    let updated = removeAndPrune(marker: token, in: splitLines(existingMarkdown))
    return joinLines(updated, newline: newline)
  }

  private static func splitLines(_ raw: String) -> [String] {
    var normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
    normalized = normalized.replacingOccurrences(of: "\r", with: "\n")
    var lines = normalized.components(separatedBy: "\n")
    if lines.last == "" { lines.removeLast() }
    return lines
  }

  private static func joinLines(_ lines: [String], newline: String) -> String {
    guard !lines.isEmpty else { return "" }
    var collapsed: [String] = []
    var blankRun = 0
    for line in lines {
      if line.trimmingCharacters(in: .whitespaces).isEmpty {
        blankRun += 1
        if blankRun <= 2 { collapsed.append("") }
      } else {
        blankRun = 0
        collapsed.append(line)
      }
    }
    while let last = collapsed.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
      collapsed.removeLast()
    }
    guard !collapsed.isEmpty else { return "" }
    return collapsed.joined(separator: newline) + newline
  }

  private static func removeAndPrune(marker token: String, in originalLines: [String]) -> [String] {
    var lines = originalLines
    var affectedDays = Set<String>()
    var affectedGroups: [(day: String?, group: String)] = []

    var index = 0
    while index < lines.count {
      if lines[index].contains(token) {
        let day = enclosingHeading(at: index, level: 2, in: lines).map {
          String($0.dropFirst(3))
        }
        let group = enclosingHeading(at: index, level: 3, in: lines).map {
          String($0.dropFirst(4))
        }
        if let day { affectedDays.insert(day) }
        if let group { affectedGroups.append((day: day, group: group)) }
        lines.remove(at: index)
      } else {
        index += 1
      }
    }

    // Prune empty `### Group` headings first so their parent `## Day` can be pruned next.
    for target in affectedGroups {
      var cursor = 0
      while cursor < lines.count {
        guard trimmedHeading(lines[cursor], level: 3) == target.group else {
          cursor += 1
          continue
        }
        if let targetDay = target.day,
          enclosingHeading(at: cursor, level: 2, in: lines) != "## \(targetDay)"
        {
          cursor += 1
          continue
        }
        let end = sectionEnd(after: cursor, level: 3, in: lines)
        let hasContent = (cursor + 1..<end).contains {
          !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !hasContent {
          lines.removeSubrange(cursor..<end)
        } else {
          cursor += 1
        }
      }
    }

    for day in affectedDays {
      var cursor = 0
      while cursor < lines.count {
        guard trimmedHeading(lines[cursor], level: 2) == day else {
          cursor += 1
          continue
        }
        let end = sectionEnd(after: cursor, level: 2, in: lines)
        let hasContent = (cursor + 1..<end).contains {
          !lines[$0].trimmingCharacters(in: .whitespaces).isEmpty
        }
        if !hasContent {
          lines.removeSubrange(cursor..<end)
        } else {
          cursor += 1
        }
      }
    }

    return lines
  }

  private static func dayInsertionIndex(for day: String, in lines: [String]) -> Int {
    var firstOlderDayIndex: Int?
    var lastDaySectionEnd: Int?
    var index = 0
    while index < lines.count {
      if let heading = trimmedHeading(lines[index], level: 2), isDayString(heading) {
        if heading < day, firstOlderDayIndex == nil {
          firstOlderDayIndex = index
        }
        lastDaySectionEnd = sectionEnd(after: index, level: 2, in: lines)
      }
      index += 1
    }
    if let firstOlderDayIndex { return firstOlderDayIndex }
    if let lastDaySectionEnd { return lastDaySectionEnd }

    // No date headings yet: place after YAML frontmatter (if any) and the first H1 block.
    var cursor = 0
    if lines.first == "---" {
      if let close = (1..<lines.count).first(where: { lines[$0] == "---" }) {
        cursor = close + 1
      }
    }
    while cursor < lines.count && lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty {
      cursor += 1
    }
    if cursor < lines.count && trimmedHeading(lines[cursor], level: 1) != nil {
      cursor += 1
      while cursor < lines.count && lines[cursor].trimmingCharacters(in: .whitespaces).isEmpty {
        cursor += 1
      }
      return cursor
    }
    return lines.count
  }

  private static func sectionEnd(after headingIndex: Int, level: Int, in lines: [String]) -> Int {
    var cursor = headingIndex + 1
    while cursor < lines.count {
      if let foundLevel = headingLevel(lines[cursor]), foundLevel <= level {
        return cursor
      }
      cursor += 1
    }
    return lines.count
  }

  private static func enclosingHeading(at index: Int, level: Int, in lines: [String]) -> String? {
    guard index > 0 else { return nil }
    for cursor in stride(from: index - 1, through: 0, by: -1) {
      guard let foundLevel = headingLevel(lines[cursor]) else { continue }
      if foundLevel == level {
        let prefix = String(repeating: "#", count: level)
        if let text = trimmedHeading(lines[cursor], level: level) {
          return "\(prefix) \(text)"
        }
        return nil
      }
      if foundLevel < level { return nil }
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

  private static func trimmedHeading(_ line: String, level: Int) -> String? {
    guard headingLevel(line) == level else { return nil }
    return line.dropFirst(level).trimmingCharacters(in: .whitespaces)
  }

  private static func isDayString(_ value: String) -> Bool {
    guard value.count == 10 else { return false }
    let chars = Array(value)
    guard chars[4] == "-", chars[7] == "-" else { return false }
    return value.enumerated().allSatisfy { offset, char in
      offset == 4 || offset == 7 || char.isASCII && char.isNumber
    }
  }
}
