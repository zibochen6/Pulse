import Foundation
import XCTest

@testable import Pulse

@MainActor
final class ResourceTerminationTests: XCTestCase {
  private func target(
    _ id: ResourceIdentity, path: String = "/bin/sleep", owner: ResourceApp? = nil
  ) -> ResourceProcess {
    ResourceProcess(id: id, name: "sleep", path: path, app: owner, usage: .sum([]))
  }

  func testProtectedProcessesAndMissingIdentitiesAreReadOnly() throws {
    let ownID = ResourceIdentity(pid: getpid(), start: 1, uid: getuid())
    let child = ResourceIdentity(pid: getpid() + 1, start: 2, uid: getuid())
    let app = ResourceApp(id: ownID, name: "Pulse", bundleID: "dev.zibochen.Pulse")
    let protected = [
      target(ownID), target(child, owner: app),
      target(.init(pid: 1, start: 1, uid: getuid())),
      target(.init(pid: 42, start: 1, uid: 0)),
      target(.init(pid: 42, start: 1, uid: getuid() + 1)),
      target(.init(pid: 42, start: 0, uid: getuid())),
      target(child, path: ""), target(child, path: "/usr/bin/nettop"),
      target(child, path: "/usr/bin/script"),
      target(child, path: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
    ]
    for process in protected {
      XCTAssertNotNil(ResourceTermination.restriction(process))
    }
    XCTAssertFalse(ResourceNative.sameExecutable("", ""))
    let link = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/bin/sleep")
    defer { try? FileManager.default.removeItem(at: link) }
    XCTAssertTrue(ResourceNative.sameExecutable(link.path, "/bin/sleep"))
    XCTAssertFalse(ResourceNative.sameExecutable("/bin/sh", "/bin/sleep"))
  }

  func testAppGroupingChecksEnclosingBundleAndActualAncestry() throws {
    let uid = getuid()
    let main = "/Applications/Browser.app/Contents/MacOS/Browser"
    let nested = "/Applications/Browser.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"
    func raw(_ pid: Int32, _ parent: Int32, _ path: String) -> ResourceRawProcess {
      .init(
        id: .init(pid: pid, start: 1, uid: uid), parent: parent,
        name: "test", path: path, cpuSeconds: nil, memory: 42, read: nil, written: nil)
    }
    let parent = getpid() + 100
    let items = [
      raw(parent, 1, main), raw(parent + 1, parent, nested), raw(parent + 2, 1, nested),
      raw(parent + 3, parent, "/Applications/Other.app/Contents/MacOS/Other"),
      raw(getpid(), 1, "/tmp/Testing.app/Contents/MacOS/Pulse"),
      raw(parent + 4, getpid(), "/usr/bin/script"),
      raw(parent + 5, parent + 4, "/bin/sleep"),
    ]
    let apps = Dictionary(
      uniqueKeysWithValues: items.prefix(4).map { p in
        (p.id.pid, ResourceApplication(name: "test", bundleID: nil, path: p.path))
      })
    var reducer = ResourceReducer()
    let snapshot = reducer.reduce(
      ResourceRawSample(
        busyTicks: 2, totalTicks: 4, memory: 4096, pressure: .normal,
        processes: items), network: .empty, applications: apps, time: 1, date: Date())
    let grouped = snapshot.rows(grouped: true)
    XCTAssertEqual(grouped.count, 4)
    XCTAssertEqual(grouped.first { $0.id.pid == parent }?.usage.memory, 84)
    XCTAssertEqual(grouped.first { $0.id.pid == parent + 2 }?.usage.memory, 42)
    XCTAssertEqual(grouped.first { $0.id.pid == parent + 3 }?.usage.memory, 42)
    let own = try XCTUnwrap(grouped.first { $0.id.pid == getpid() })
    XCTAssertEqual(own.children.count, 3)
    for child in own.children {
      XCTAssertNotNil(ResourceTermination.restriction(child))
    }
  }

  func testOnlySelectedInstanceQuitsAndOldIDsAreRejected() async throws {
    let one = Process()
    let two = Process()
    defer {
      for child in [one, two] where child.isRunning { child.terminate() }
    }
    for child in [one, two] {
      child.executableURL = URL(fileURLWithPath: "/bin/sleep")
      child.arguments = ["15"]
      try child.run()
    }
    let id = try XCTUnwrap(ResourceNative.identity(pid: one.processIdentifier))
    let selected = target(id)
    let stale = target(.init(pid: id.pid, start: id.start + 1, uid: id.uid))
    let changedExecutable = target(id, path: "/bin/echo")
    XCTAssertTrue(ResourceNative.matches(selected))
    XCTAssertFalse(ResourceNative.matches(stale))
    XCTAssertFalse(ResourceNative.matches(changedExecutable))
    XCTAssertNotNil(ResourceTermination.request(stale, force: true))
    XCTAssertNotNil(ResourceTermination.request(changedExecutable, force: false))
    XCTAssertTrue(one.isRunning)
    XCTAssertTrue(two.isRunning)

    XCTAssertNil(ResourceTermination.request(selected, force: false))
    for _ in 0..<100 where one.isRunning {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(ResourceTermination.hasExited(selected))
    XCTAssertTrue(two.isRunning)
  }

  func testForceOnlyTargetsDisposableTaskIgnoringNormalTermination() async throws {
    let child = Process()
    let input = Pipe()
    let output = Pipe()
    child.executableURL = URL(fileURLWithPath: "/bin/sh")
    child.arguments = ["-c", "trap '' TERM; printf 1; read -t 15 value"]
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    defer { try? input.fileHandleForWriting.close() }
    XCTAssertEqual(output.fileHandleForReading.readData(ofLength: 1), Data("1".utf8))
    let row = try XCTUnwrap(
      ResourceNative.sample().processes.first {
        $0.id.pid == child.processIdentifier
      })
    XCTAssertNotNil(row.cpuSeconds)
    XCTAssertNotNil(row.memory)
    let selected = target(row.id, path: row.path)
    XCTAssertNil(ResourceTermination.request(selected, force: false))
    try await Task.sleep(for: .milliseconds(120))
    XCTAssertFalse(ResourceTermination.hasExited(selected))
    XCTAssertNil(ResourceTermination.request(selected, force: true))
    for _ in 0..<100 where child.isRunning {
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTAssertTrue(ResourceTermination.hasExited(selected))
    if !child.isRunning { XCTAssertEqual(child.terminationStatus, SIGKILL) }
  }
}
