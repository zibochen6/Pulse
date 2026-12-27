import Darwin
import Foundation

/// The non-sandboxed preview stores only the explicitly selected directory.
/// In particular, a missing removable volume must never be recreated locally.
struct RecordingDestination: Sendable {
  static let preference = "screenRecordingDirectory"
  let directory: URL
  let createIfMissing: Bool

  init(defaults: UserDefaults) {
    if let custom = defaults.url(forKey: Self.preference), custom.isFileURL {
      self.init(directory: custom)
    } else {
      self.init(
        directory: URL.moviesDirectory.appending(path: "Pulse", directoryHint: .isDirectory),
        createIfMissing: true)
    }
  }

  init(directory: URL, createIfMissing: Bool = false) {
    self.directory = directory
    self.createIfMissing = createIfMissing
  }

  func prepare(date: Date = .now) throws -> RecordingOutput {
    let fm = FileManager.default
    if createIfMissing {
      try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    guard directory.isFileURL,
      try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
    else { throw RecordingFileError.unavailable }

    // A private, same-volume staging directory tests actual create access, keeps a
    // partial MP4 out of Finder, and gives AVAssetWriter a fresh, nonexistent URL.
    let staging = directory.appending(
      path: ".Pulse-\(UUID().uuidString)", directoryHint: .isDirectory)
    try fm.createDirectory(
      at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd-HHmmss"
    return RecordingOutput(
      temporary: staging.appendingPathComponent("Recording.mp4"),
      baseName: "Pulse-" + formatter.string(from: date))
  }
}

enum RecordingFileError: Error {
  case unavailable, empty, interrupted
}

struct RecordingOutput: Sendable {
  let temporary: URL
  let baseName: String
  private var staging: URL { temporary.deletingLastPathComponent() }

  /// Only used for a movie the engine has already finished and verified.
  func publish() throws -> URL {
    guard try isNonemptyFile() else { throw RecordingFileError.empty }
    let folder = staging.deletingLastPathComponent()
    for number in 1...1000 {
      let name = number == 1 ? baseName : "\(baseName)-\(number)"
      let url = folder.appendingPathComponent(name).appendingPathExtension("mp4")
      // A separate existence check could overwrite a file created by another
      // app between the check and the move. Never replace an existing movie.
      let result = temporary.withUnsafeFileSystemRepresentation { from -> Int32 in
        url.withUnsafeFileSystemRepresentation { to -> Int32 in
          guard let from, let to else { return EINVAL }
          return renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        }
      }
      if result == 0 {
        removeEmptyDirectory()
        return url
      }
      if result == EEXIST { continue }
      // External file systems may not implement exclusive rename.
      if result == ENOTSUP || result == EINVAL {
        do {
          try FileManager.default.moveItem(at: temporary, to: url)
          removeEmptyDirectory()
          return url
        } catch CocoaError.fileWriteFileExists {
          continue
        }
      }
      throw RecordingFileError.unavailable
    }
    throw RecordingFileError.unavailable
  }

  /// Preserve any nonempty file after an encoder failure. Never recursively
  /// remove a directory, and don't present an unverified file as a success.
  func recoverAfterFailure() -> URL? {
    if let nonempty = try? isNonemptyFile() {
      if nonempty { return temporary }
      temporary.withUnsafeFileSystemRepresentation { if let path = $0 { _ = unlink(path) } }
    }
    removeEmptyDirectory()
    return nil
  }

  private func isNonemptyFile() throws -> Bool {
    let values = try temporary.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard values.isRegularFile == true, values.isSymbolicLink != true else {
      throw RecordingFileError.unavailable
    }
    return (values.fileSize ?? 0) > 0
  }

  private func removeEmptyDirectory() {
    staging.withUnsafeFileSystemRepresentation { if let path = $0 { _ = rmdir(path) } }
  }
}
