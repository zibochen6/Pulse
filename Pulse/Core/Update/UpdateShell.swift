import Darwin
import Foundation

/// Small wrapper around `Process` for the macOS tools the updater relies on.
/// Output is captured so callers can parse `codesign` reports.
enum UpdateShell {
  struct Output: Sendable {
    let status: Int32
    let stdout: String
    let stderr: String
    var combined: String { stdout + stderr }
    var succeeded: Bool { status == 0 }
  }

  @discardableResult
  static func run(_ executable: String, _ arguments: [String]) throws -> Output {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    let standardOutput = Pipe()
    let standardError = Pipe()
    process.standardOutput = standardOutput
    process.standardError = standardError
    do {
      try process.run()
    } catch {
      throw UpdateVerificationError.unreadableBundle(
        "Could not run \(executable): \(error.localizedDescription)")
    }
    // A codesign report can fill stderr before stdout closes. Drain whichever
    // pipe is ready, including trailing bytes delivered with POLLHUP.
    var descriptors = [standardOutput, standardError].map {
      pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
    }
    var output = [Data(), Data()]
    var buffer = [UInt8](repeating: 0, count: 8192)
    do {
      while descriptors.contains(where: { $0.fd >= 0 }) {
        let ready = Darwin.poll(&descriptors, nfds_t(descriptors.count), -1)
        if ready < 0 && errno == EINTR { continue }
        guard ready > 0 else { throw UpdateVerificationError.unreadableBundle(executable) }
        for i in descriptors.indices where descriptors[i].revents != 0 {
          let read = Darwin.read(descriptors[i].fd, &buffer, buffer.count)
          if read < 0 && errno == EINTR { continue }
          guard read >= 0, output[i].count + read <= 65_536 else {
            throw UpdateVerificationError.unreadableBundle(executable)
          }
          if read == 0 {
            descriptors[i].fd = -1
          } else {
            output[i].append(buffer, count: read)
          }
        }
      }
    } catch {
      try? standardOutput.fileHandleForReading.close()
      try? standardError.fileHandleForReading.close()
      if process.isRunning { process.terminate() }
      process.waitUntilExit()
      throw error
    }
    process.waitUntilExit()
    return Output(
      status: process.terminationStatus,
      stdout: String(decoding: output[0], as: UTF8.self),
      stderr: String(decoding: output[1], as: UTF8.self)
    )
  }
}
