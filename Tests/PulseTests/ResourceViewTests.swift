import AppKit
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class ResourceViewTests: XCTestCase {
  private func sample(_ tick: UInt64) -> ResourceFrame {
    func id(_ pid: Int32) -> ResourceIdentity {
      ResourceIdentity(pid: pid, start: UInt64(pid), uid: 501)
    }
    func usage(_ cpu: Double?, _ mb: Double) -> ResourceUsage {
      ResourceUsage(
        cpu: cpu, memory: mb * 1_048_576, read: 302_458, written: 26_981,
        download: 8_400_000, upload: 53_200)
    }
    let app = ResourceApp(id: id(220), name: "Example Browser", bundleID: nil)
    let date = Date(timeIntervalSince1970: Double(tick) + 1_700_000_000)
    let processes = [
      ResourceProcess(
        id: id(220), name: "Browser", path: "/example", app: app, usage: usage(35, 1100)),
      ResourceProcess(
        id: id(221), name: "Renderer", path: "/render", app: app, usage: usage(98, 42)),
      ResourceProcess(
        id: id(222), name: "Python", path: "/python", app: nil, usage: usage(112, 1800)),
      ResourceProcess(
        id: id(223), name: "Python", path: "/other", app: nil, usage: usage(nil, 530)),
    ]
    return ResourceFrame(
      id: tick * 1000, date: date,
      usage: usage(tick == 12 ? 98 : Double(tick % 6) * 3 + 22, 16_800), pressure: .warning,
      processes: processes, networkUpdated: date, gap: tick == 0 || tick == 5)
  }

  func testGroupSortExpandAndSearchByChildNameAndPID() async {
    var ranking = ResourceRanking()
    let frame = sample(0)
    let result = ranking.items(in: frame)
    XCTAssertEqual(result.map(\.name), ["Example Browser", "Python", "Python"])
    XCTAssertEqual(result.first?.usage.cpu, 133)
    ranking.expanded.insert(frame.processes[0].id)
    let expanded = ranking.items(in: frame)
    XCTAssertEqual(
      expanded.map(\.name), ["Example Browser", "Renderer", "Browser", "Python", "Python"])
    XCTAssertEqual(Set(expanded.map(\.id)).count, expanded.count)
    ranking.expanded.removeAll()
    for query in ["  render ", "221"] {
      ranking.search = query
      XCTAssertEqual(ranking.items(in: frame).map(\.name), ["Example Browser", "Renderer"])
    }
    ranking.search = ""
    ranking.grouped = false
    ranking.descending = false
    XCTAssertEqual(ranking.items(in: frame).map { $0.target.id.pid }, [220, 221, 222, 223])
    ranking.metric = .memory
    ranking.descending = true
    XCTAssertEqual(ranking.items(in: frame).map { $0.target.id.pid }, [222, 220, 223, 221])
  }

  func testHeldOrderRefreshesValuesButNeverReassignsAnExitedSlot() async {
    let ranking = ResourceRanking()
    let original = sample(0)
    let initial = ranking.items(in: original)
    let order = ResourceRankOrder(initial, ranking: ranking, timestamp: 1_000)
    XCTAssertFalse(order.shouldRefresh(at: 5_999, held: false))
    XCTAssertTrue(order.shouldRefresh(at: 6_000, held: false))
    XCTAssertFalse(order.shouldRefresh(at: 100_000, held: true))

    let python = original.processes[2]
    let busy = ResourceUsage(
      cpu: 250, memory: 512, read: 10, written: 10, download: 0, upload: 0)
    let swapped = ResourceProcess(
      id: python.id, name: python.name, path: python.path, app: nil, usage: busy)
    let moved = ResourceProcess(
      id: python.id, name: python.name, path: "/another", app: nil, usage: busy)
    let recycled = ResourceProcess(
      id: .init(pid: python.id.pid, start: 888, uid: python.id.uid),
      name: python.name, path: python.path, app: nil, usage: busy)
    func latest(_ replacement: [ResourceProcess], time: UInt64 = 100_000) -> ResourceFrame {
      ResourceFrame(
        id: time, date: original.date, usage: original.usage, pressure: original.pressure,
        processes: original.processes.filter { $0.id != python.id } + replacement,
        networkUpdated: nil, gap: false)
    }
    let changed = latest([swapped])
    let sorted = ranking.items(in: changed)
    XCTAssertEqual(sorted.first?.target.id, python.id)
    let pinned = ranking.items(in: changed, retaining: order, held: true)
    XCTAssertEqual(pinned.map(\.id), initial.map(\.id))
    XCTAssertEqual(pinned[1].usage.cpu, 250)
    XCTAssertTrue(pinned[1].available)
    let before = ranking.items(in: latest([swapped], time: 5_999), retaining: order)
    XCTAssertEqual(before.map(\.id), initial.map(\.id))
    XCTAssertEqual(before[1].usage.cpu, 250)
    let due = ranking.items(in: latest([swapped], time: 6_000), retaining: order)
    XCTAssertEqual(due.map(\.id), sorted.map(\.id))
    let expanded = order.toggling(initial[0].target.id, in: changed)
    let rows = expanded.ranking.items(in: changed, retaining: expanded, held: true)
    XCTAssertEqual(
      rows.map(\.name), ["Example Browser", "Renderer", "Browser", "Python", "Python"])
    let collapsed = expanded.toggling(initial[0].target.id, in: changed)
    XCTAssertEqual(collapsed.updatingValues(from: sorted).map(\.id), initial.map(\.id))

    for replacement in [[], [moved], [recycled]] {
      let held = ranking.items(in: latest(replacement), retaining: order, held: true)
      XCTAssertEqual(held.map(\.id), initial.map(\.id))
      XCTAssertFalse(held[1].available)
      XCTAssertNil(held[1].usage.cpu)
      XCTAssertEqual(held[1].target.path, python.path)
    }
  }

  func testStableOrderMatchesSortedSlotLookupAndInvalidatesOnFilterChanges() {
    let frame = sample(1)
    let next = ResourceFrame(
      id: 2_000, date: frame.date, usage: frame.usage, pressure: frame.pressure,
      processes: frame.processes.reversed(), networkUpdated: nil, gap: false)
    for query in ["", "renderer", "220", "Python", "unmatched"] {
      for grouped in [false, true] {
        var ranking = ResourceRanking()
        ranking.grouped = grouped
        ranking.search = query
        ranking.expanded.insert(frame.processes[0].id)
        let order = ResourceRankOrder(
          ranking.items(in: frame), ranking: ranking, timestamp: frame.id)
        let expected = order.updatingValues(from: ranking.items(in: next))
        let actual = ranking.items(in: next, retaining: order)
        XCTAssertEqual(actual.map(\.id), expected.map(\.id))
        XCTAssertEqual(actual.map(\.usage), expected.map(\.usage))
        XCTAssertEqual(actual.map(\.open), expected.map(\.open))
        XCTAssertEqual(actual.map(\.available), expected.map(\.available))

        ranking.search = query.isEmpty ? "Renderer" : ""
        XCTAssertEqual(
          ranking.items(in: next, retaining: order, held: true).map(\.id),
          ranking.items(in: next).map(\.id))
      }
    }
  }

  func testLocatingHistoricalProcessChecksIdentityAndExecutable() async {
    let original = sample(0).processes[2]
    let current = sample(1).processes[2]
    XCTAssertTrue(original.matchesLive(current))
    let recycledID = ResourceIdentity(pid: original.id.pid, start: 999, uid: original.id.uid)
    let recycled = ResourceProcess(
      id: recycledID, name: original.name, path: original.path,
      app: original.app, usage: original.usage)
    let replaced = ResourceProcess(
      id: original.id, name: original.name, path: "/new",
      app: original.app, usage: original.usage)
    XCTAssertFalse(original.matchesLive(recycled))
    XCTAssertFalse(original.matchesLive(replaced))
    let unknown = ResourceProcess(
      id: original.id, name: original.name, path: "", app: nil, usage: original.usage)
    XCTAssertFalse(unknown.matchesLive(unknown))
  }

  func testCloseAndExplicitOpenRequestLiveSelection() async {
    let controller = ResourceController(preview: [sample(1)])
    controller.setVisible(true)
    let before = controller.liveRequest
    controller.setVisible(false)
    XCTAssertEqual(controller.liveRequest, before + 1)
    controller.setVisible(true)
    controller.showLive()
    XCTAssertEqual(controller.liveRequest, before + 2)
    XCTAssertEqual(controller.history.count, 1)
  }

  func testPreviewRejectsLiveSamplingAndDefaultProcessActions() async {
    let frame = sample(0)
    let controller = ResourceController(preview: [frame], protection: { _ in nil })
    XCTAssertFalse(controller.allowsLiveAccess)
    controller.start()
    controller.request(frame.processes[0], force: false)
    XCTAssertEqual(controller.action, .failed("Protected process"))
    XCTAssertEqual(controller.history.count, 1)
  }

  func testLateExitClearsPendingForceChoice() async throws {
    let target = sample(0).processes[2]
    var gone = false
    let controller = ResourceController(
      preview: [sample(0)], send: { _, _ in nil }, exited: { _ in gone }, protection: { _ in nil })
    controller.request(target, force: false)
    for _ in 0..<80 where controller.action == .waiting(target) {
      try await Task.sleep(for: .milliseconds(100))
    }
    XCTAssertEqual(controller.action, .unresponsive(target))
    gone = true
    controller.accept(sample(6))
    XCTAssertEqual(controller.action, .exited(target.name))
    controller.request(target, force: true)
    XCTAssertEqual(controller.action, .exited(target.name))
  }

  func testScrubbingUsesActualTimeAndHandlesChartEdges() {
    let points = [0, 100, 800, 1000].map {
      ResourceTimelineView.Point(id: UInt64($0), date: Date(), value: 1, gap: false)
    }
    let chart = ResourceTimelineView(points: points, metric: .cpu, selection: .constant(nil))
    XCTAssertEqual(chart.nearestSample(at: -20, width: 108), 0)
    XCTAssertEqual(chart.nearestSample(at: 36, width: 108), 100)
    XCTAssertEqual(chart.nearestSample(at: 84, width: 108), 800)
    XCTAssertEqual(chart.nearestSample(at: 120, width: 108), 1000)
  }

  func testZeroAndMissingReadingsStayDistinct() async {
    XCTAssertEqual(ResourceFormat.bytes(0, rate: true), "0 B/s")
    XCTAssertEqual(ResourceFormat.bytes(nil, rate: true), "—")
    XCTAssertEqual(ResourceFormat.percent(nil), "—")
    XCTAssertEqual(ResourceFormat.percent(185), "185%")
  }

  func testResourceMonitorAndSummaryAtActualWidths() async throws {
    let controller = ResourceController(
      preview: (0...30).map { sample(UInt64($0)) },
      send: { _, _ in
        XCTFail("Unexpected action")
        return nil
      },
      protection: { $0.id.pid == 223 ? "Protected process" : nil })
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("PulseResourceRender")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      let views: [(String, AnyView, NSSize)] = [
        (
          "monitor",
          AnyView(
            ResourceMonitorView(controller: controller)
              .environment(\.pulseHasWindowTitlebar, true)), NSSize(width: 611, height: 492)
        ),
        (
          "summary", AnyView(ResourceSummaryView(controller: controller, open: {})),
          NSSize(width: 400, height: 30)
        ),
      ]
      for (name, view, size) in views {
        let host = NSHostingView(rootView: view.background(PulseDesignTokens.background))
        host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertEqual(host.bounds.size, size)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: out.appendingPathComponent("\(appearance.rawValue)-\(name).png"))
      }
    }
  }
}
