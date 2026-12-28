import Darwin
import Foundation

/// Stateless file helpers shared by Pulse's Markdown task logs. Enforces regular
/// file/directory checks via `lstat` (rejecting symbolic links), atomic writes,
/// and exact byte read-back verification.
enum TaskMarkdownFileIO {
  enum Failure: Error, Equatable {
    case symlinkRejected
    case writeFailed
    case verificationFailed
  }

  static func readTextIfPresent(_ url: URL) throws -> String? {
    guard let data = try readDataIfPresent(url) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  static func readDataIfPresent(_ url: URL) throws -> Data? {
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
      throw Failure.writeFailed
    }
  }

  static func writeVerified(_ data: Data, to url: URL, creatingDirectory directory: URL) throws {
    try verifyDirectoryOrMissing(directory)
    try verifyRegularOrMissing(url)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try verifyDirectoryOrMissing(directory)
      try data.write(to: url, options: .atomic)
    } catch let failure as Failure {
      throw failure
    } catch {
      throw Failure.writeFailed
    }
    guard let reread = try? Data(contentsOf: url), reread == data else {
      throw Failure.verificationFailed
    }
  }

  /// Checks every directory strictly below `root` on the path to `fileURL` so
  /// intermediate symlinks inside a vault cannot redirect writes outside it.
  static func verifyIntermediateDirectories(for fileURL: URL, below root: URL) throws {
    let rootComponents = root.standardizedFileURL.pathComponents
    let dirComponents = fileURL.deletingLastPathComponent().standardizedFileURL.pathComponents
    guard dirComponents.starts(with: rootComponents) else {
      throw Failure.symlinkRejected
    }
    var current = root.standardizedFileURL
    for component in dirComponents.dropFirst(rootComponents.count) {
      current.appendPathComponent(component, isDirectory: true)
      try verifyDirectoryOrMissing(current)
    }
  }

  static func verifyRegularOrMissing(_ url: URL) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw Failure.writeFailed
    }
    guard info.st_mode & S_IFMT == S_IFREG else {
      throw Failure.symlinkRejected
    }
  }

  static func verifyDirectoryOrMissing(_ url: URL) throws {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
      if errno == ENOENT { return }
      throw Failure.writeFailed
    }
    guard info.st_mode & S_IFMT == S_IFDIR else {
      throw Failure.symlinkRejected
    }
  }
}
