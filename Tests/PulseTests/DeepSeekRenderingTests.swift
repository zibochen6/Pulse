import AppKit
import SwiftUI
import XCTest

@testable import Pulse

@MainActor
final class DeepSeekRenderingTests: XCTestCase {
  func testBusyGlyphPreservesItsIdleMarkUntilTheDelayAndRestoresItAfterCompletion() throws {
    let now = ContinuousClock.Instant.now

    func renderMark(isBusy: Bool, startedAt: ContinuousClock.Instant?) throws -> NSBitmapImageRep {
      let renderer = ImageRenderer(
        content: PulseBusyGlyph(isBusy: isBusy, startedAt: startedAt) {
          Rectangle().fill(Color.red).frame(width: 18, height: 18)
        }
        .frame(width: 24, height: 24)
        .foregroundStyle(Color.black)
        .background(Color.white)
        .environment(\.pulseReduceMotionOverride, true))
      renderer.scale = 2
      let data = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
      return try XCTUnwrap(NSBitmapImageRep(data: data))
    }

    let waiting = try renderMark(isBusy: true, startedAt: now.advanced(by: .seconds(30)))
    let ongoing = try renderMark(isBusy: true, startedAt: now.advanced(by: .seconds(-1)))
    let finished = try renderMark(isBusy: false, startedAt: now.advanced(by: .seconds(-1)))
    XCTAssertEqual(waiting.size, ongoing.size)
    XCTAssertEqual(ongoing.size, finished.size)

    func redDominance(_ bitmap: NSBitmapImageRep) throws -> CGFloat {
      let color = try XCTUnwrap(
        bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?
          .usingColorSpace(.deviceRGB))
      return color.redComponent - color.greenComponent
    }
    XCTAssertGreaterThan(try redDominance(waiting), 0.5)
    XCTAssertLessThan(try redDominance(ongoing), 0.05)
    XCTAssertGreaterThan(try redDominance(finished), 0.5)
    let showsStaticMark = (0..<ongoing.pixelsHigh).contains { y in
      (0..<ongoing.pixelsWide).contains { x in
        guard let pixel = ongoing.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
          return false
        }
        return pixel.alphaComponent > 0.8 && pixel.brightnessComponent < 0.5
      }
    }
    XCTAssertTrue(showsStaticMark, "Reduce Motion still presents a visible busy indicator")
  }

  func testBalanceVisibilityPersistsAndEachCardCanBeHiddenIndependently() throws {
    let suite = "PulseBalanceVisibility.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let config = AppConfig(defaults: defaults, loginItemService: RenderLoginItems())
    XCTAssertTrue(config.vipBalanceEnabled)
    XCTAssertTrue(config.deepSeekBalanceEnabled)
    let usage = UsageController(provider: InactiveSettingsProvider())
    let localTasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))

    for (showVIP, showDeepSeek) in [(false, true), (true, false), (false, false), (true, true)] {
      config.setVIPBalanceEnabled(showVIP)
      config.setDeepSeekBalanceEnabled(showDeepSeek)
      let capture = HeaderFrameCapture()
      let root = home(
        defaults: defaults, localTasks: localTasks, usage: usage, vipUsage: usage,
        deepSeekUsage: usage, pages: PopoverPageController(), antigravityUsage: usage
      ).overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
        GeometryReader { proxy in
          HeaderFrameCaptureView(frames: anchors.mapValues { proxy[$0] }, capture: capture)
        }
        .allowsHitTesting(false)
      }
      _ = try render(NSHostingView(rootView: root), appearance: .aqua)
      XCTAssertEqual(capture.frames["openVIPUsageButton"] != nil, showVIP)
      XCTAssertEqual(capture.frames["openDeepSeekUsageButton"] != nil, showDeepSeek)
      XCTAssertNotNil(capture.frames["openUsageButton"])
      XCTAssertNotNil(capture.frames["openAntigravityUsageButton"])
    }
  }

  func testAntigravityIconRendersColoredPixelsAtHomeSize() throws {
    let renderer = ImageRenderer(content: AntigravityProviderIcon(size: 16))
    renderer.scale = 2
    let image = try XCTUnwrap(renderer.nsImage?.tiffRepresentation)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: image))
    let colored = (0..<bitmap.pixelsHigh).reduce(0) { count, y in
      count
        + (0..<bitmap.pixelsWide).filter { x in
          guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else {
            return false
          }
          let channels = [color.redComponent, color.greenComponent, color.blueComponent]
          let spread = (channels.max() ?? 0) - (channels.min() ?? 0)
          return color.alphaComponent > 0.8 && spread > 0.25
        }.count
    }
    XCTAssertGreaterThan(colored, 45, "A white tile or monochrome fallback is insufficient")
  }

  func testResourceSummarySharesOnlyMatchingMemoryUnits() {
    let gib = Double(1 << 30)
    XCTAssertEqual(ResourceSummaryView.memoryText(10.5 * gib, capacity: 24 * gib), "10.5 / 24 GB")
    XCTAssertEqual(ResourceSummaryView.memoryText(nil, capacity: 24 * gib), "— / 24 GB")
    XCTAssertEqual(ResourceSummaryView.memoryText(0.5 * gib, capacity: 24 * gib), "512 MB / 24 GB")
    XCTAssertEqual(ResourceSummaryView.memoryText(900 * gib, capacity: 1024 * gib), "900 GB / 1 TB")
  }

  func testResourceEntryKeepsHomeActionsAndOpensTheSameToolbox() throws {
    let suite = "PulseResourceHome.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let tasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))
    let usage = UsageController(provider: InactiveSettingsProvider())
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("PulseResourceRender")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let presentation = ToolboxPresentation(defaults: defaults)
    let example = ResourceUsage(
      cpu: 93, memory: 11_750_000_000, read: 2048, written: 1024,
      download: 13_000_000, upload: 990_000)
    let rows = (1...6).map { index in
      ResourceProcess(
        id: .init(pid: Int32(420 + index), start: 10, uid: getuid()),
        name: ["Render", "Python", "Browser", "Editor", "Docker", "Preview"][index - 1],
        path: "/test/worker", app: nil,
        usage: ResourceUsage(
          cpu: 142 / Double(index), memory: 1_024_000_000 / Double(index),
          read: 2048, written: 1024, download: 0, upload: 0))
    }
    let frames = (0...35).map { tick in
      let value = ResourceUsage(
        cpu: tick > 30 ? 93 : 26 + Double(tick % 5) * 4,
        memory: example.memory, read: example.read, written: example.written,
        download: example.download, upload: example.upload)
      return ResourceFrame(
        id: UInt64(tick) * 3000, date: Date(timeIntervalSince1970: Double(tick * 3)),
        usage: value, pressure: .normal, processes: rows, networkUpdated: nil, gap: tick == 0)
    }
    let resources = ResourceController(preview: frames)
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      var reference = [String: CGRect]()
      for enabled in [false, true] {
        var root = home(
          defaults: defaults, localTasks: tasks, usage: usage, vipUsage: usage,
          deepSeekUsage: usage, pages: PopoverPageController(), antigravityUsage: usage)
        root.networkStatus = NetworkStatusController(snapshot: nil)
        if enabled {
          root.resources = resources
          root.onOpenResources = { presentation.open(.resources) }
        }
        let capture = HeaderFrameCapture()
        let view = root.overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
          GeometryReader { proxy in
            HeaderFrameCaptureView(frames: anchors.mapValues { proxy[$0] }, capture: capture)
          }.allowsHitTesting(false)
        }
        let bitmap = try render(NSHostingView(rootView: view), appearance: appearance)
        guard enabled else { reference = capture.frames; continue }
        for id in [
          "openSettingsButton", "openToolboxButton", "openQuickCopyButton",
          "focusTimerButton", "editRecordingButton",
        ] {
          XCTAssertEqual(try XCTUnwrap(capture.frames[id]), try XCTUnwrap(reference[id]), id)
        }
        let summary = try XCTUnwrap(capture.frames["resourceSummary"])
        let card = try XCTUnwrap(capture.frames["openUsageButton"])
        XCTAssertEqual(summary.minX, PulseDesignTokens.contentInset, accuracy: 0.5)
        XCTAssertEqual(
          summary.maxX, HomeView.popoverSize.width - PulseDesignTokens.contentInset, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(card.minY - summary.maxY, 6)
        XCTAssertEqual(
          card.minY - (try XCTUnwrap(reference["openUsageButton"])).minY, 30, accuracy: 0.5)
        try save(bitmap, to: out.appendingPathComponent("\(appearance.rawValue)-home.png"))
        root.onOpenResources()
        XCTAssertEqual(presentation.selectedTool, .resources)
        let video = VideoToGifController(defaults: defaults)
        let toolbox = ToolboxView(
          config: root.config, presentation: presentation,
          videoToGif: video, resources: resources)
        let host = NSHostingView(rootView: toolbox)
        host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.frame = NSRect(origin: .zero, size: ToolboxWindowController.contentSize)
        host.layoutSubtreeIfNeeded()
        let tools = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: tools)
        XCTAssertEqual(host.bounds.size, ToolboxWindowController.contentSize)
        try save(tools, to: out.appendingPathComponent("\(appearance.rawValue)-toolbox.png"))
        presentation.open(.videoToGif)
        XCTAssertEqual(presentation.selectedTool, .videoToGif)
      }
    }
  }

  func testNetworkStatusFitsHomeAndPreservesToolbar() throws {
    let suite = "PulseNetworkRender.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let tasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))
    let usage = UsageController(provider: InactiveSettingsProvider())
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("PulseNetworkRender")
    try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let route = NetworkRoute.proxy(socks: false, authority: "127.0.0.1:7890")
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      var reference = [String: CGRect]()
      for (index, code) in ["baseline", "SG", "US", "GS", "error", "loading"].enumerated() {
        let pages = PopoverPageController()
        var root = home(
          defaults: defaults, localTasks: tasks, usage: usage, vipUsage: usage,
          deepSeekUsage: usage, pages: pages)
        let latency = code == "GS" ? 12345 : (code == "US" ? 1070 : 387)
        let samples = NetworkSite.allCases.map {
          NetworkReading(
            site: $0, milliseconds: latency,
            exit: $0 == .edge ? NetworkExit(trace: "ip=2001:db8::9\nloc=\(code)") : nil)
        }
        if code != "baseline" {
          root.networkStatus = NetworkStatusController(
            snapshot: code == "loading"
              ? nil : NetworkSnapshot(route: route, samples: code == "error" ? [] : samples))
        }
        let capture = HeaderFrameCapture()
        let view = root.environment(\.locale, Locale(identifier: code == "SG" ? "zh-Hans" : "en"))
          .overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
            GeometryReader { proxy in
              HeaderFrameCaptureView(frames: anchors.mapValues { proxy[$0] }, capture: capture)
            }.allowsHitTesting(false)
          }
        let host = NSHostingView(rootView: view)
        let bitmap = try render(host, appearance: appearance)
        if index == 0 { reference = capture.frames; continue }
        for id in [
          "openSettingsButton", "openToolboxButton", "openQuickCopyButton", "focusTimerButton",
          "editRecordingButton", "providerDivider",
        ] {
          XCTAssertEqual(try XCTUnwrap(capture.frames[id]), try XCTUnwrap(reference[id]), id)
        }
        let frame = try XCTUnwrap(capture.frames["networkStatusButton"])
        XCTAssertLessThanOrEqual(frame.width, 165.5)
        XCTAssertEqual(frame.midY, try XCTUnwrap(reference["focusTimerButton"]).midY, accuracy: 0.5)
        XCTAssertLessThan(frame.maxX, try XCTUnwrap(reference["editRecordingButton"]).minX)
        XCTAssertGreaterThanOrEqual(frame.minX, 15.5)
        try save(bitmap, to: out.appendingPathComponent("\(appearance.rawValue)-\(code).png"))
        pages.showQuickCopy()
        _ = try render(host, appearance: appearance)
        XCTAssertNil(capture.frames["networkStatusButton"])
      }
    }
  }

  func testActualHeaderFramesAndRepresentativeRendersInBothAppearances() async throws {
    let suite = "PulseDeepSeekRender.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = URL(fileURLWithPath: "/tmp/PulseDeepSeekRender", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let localURL = directory.appendingPathComponent("synthetic-tasks-\(UUID()).json")
    defer { try? FileManager.default.removeItem(at: localURL) }
    let localTasks = LocalTaskController(store: LocalTaskStore(fileURL: localURL))
    await localTasks.refresh()
    let added = await localTasks.saveTask(
      id: nil, text: "Review DeepSeek integration", tagIDs: [], newTagNames: ["Project"])
    XCTAssertTrue(added)
    let usages = [0, 1, 3, 20]
    for count in usages {
      let usage = UsageController(
        provider: RenderSnapshotProvider(snapshot: codexSnapshot(count: max(1, count))))
      let vipUsage = UsageController(
        provider: RenderSnapshotProvider(
          snapshot: moneySnapshot(
            provider: "88vip", amount: count == 0 ? "0" : count == 1 ? "104.22" : "123456789012.34",
            currency: "USD")))
      let deepSeekUsage = UsageController(
        provider: RenderSnapshotProvider(
          snapshot: moneySnapshot(
            provider: "deepseek",
            amount: count == 0 ? "0" : count == 1 ? "42.68" : "987654321098.76", currency: "CNY")
        ))
      await usage.refresh()
      await vipUsage.refresh()
      await deepSeekUsage.refresh()
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        let capture = HeaderFrameCapture()
        let root = home(
          defaults: defaults, localTasks: localTasks, usage: usage, vipUsage: vipUsage,
          deepSeekUsage: deepSeekUsage, pages: PopoverPageController()
        ).overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
          GeometryReader { proxy in
            HeaderFrameCaptureView(
              frames: anchors.mapValues { proxy[$0] }, capture: capture)
          }
          .allowsHitTesting(false)
        }
        let host = NSHostingView(rootView: root)
        let bitmap = try render(host, appearance: appearance)
        let ids = [
          "openUsageButton", "openVIPUsageButton", "openDeepSeekUsageButton", "openSettingsButton",
          "openToolboxButton", "focusTimerButton", "editRecordingButton", "openQuickCopyButton",
        ]
        XCTAssertEqual(Set(capture.frames.keys), Set(ids + ["providerDivider"]))
        for id in ids {
          let frame = try XCTUnwrap(capture.frames[id], id)
          XCTAssertGreaterThanOrEqual(frame.minX, PulseDesignTokens.contentInset - 0.5, id)
          if count <= 1 {
            XCTAssertLessThanOrEqual(
              frame.maxX, HomeView.popoverSize.width - PulseDesignTokens.contentInset + 0.5, id)
          }
          XCTAssertGreaterThan(frame.height, 20, id)
          for other in ids where other != id {
            let otherFrame = try XCTUnwrap(capture.frames[other])
            XCTAssertFalse(
              frame.insetBy(dx: 0.1, dy: 0.1).intersects(otherFrame), "\(id) overlaps \(other)")
          }
        }
        let codex = try XCTUnwrap(capture.frames["openUsageButton"])
        let settings = try XCTUnwrap(capture.frames["openSettingsButton"])
        let toolbox = try XCTUnwrap(capture.frames["openToolboxButton"])
        let focusTimer = try XCTUnwrap(capture.frames["focusTimerButton"])
        let clip = try XCTUnwrap(capture.frames["editRecordingButton"])
        let copy = try XCTUnwrap(capture.frames["openQuickCopyButton"])
        XCTAssertLessThanOrEqual(clip.maxX, focusTimer.minX)
        XCTAssertLessThanOrEqual(focusTimer.maxX, copy.minX)
        XCTAssertLessThanOrEqual(copy.maxX, toolbox.minX)
        XCTAssertLessThanOrEqual(toolbox.maxX, settings.minX)
        for frame in [clip, focusTimer, copy, toolbox] {
          XCTAssertEqual(frame.width, settings.width, accuracy: 1)
          XCTAssertEqual(frame.height, settings.height, accuracy: 0.5)
          XCTAssertEqual(frame.midY, settings.midY, accuracy: 0.5)
          XCTAssertLessThanOrEqual(frame.width, 32)
        }
        // Quota cards stay below the toolbar even when their amounts are long.
        XCTAssertGreaterThan(
          codex.minY, settings.maxY, "The quota strip sits below the toolbar")
        XCTAssertEqual(
          codex.minX, PulseDesignTokens.contentInset, accuracy: 0.5,
          "Indicators start at the leading inset")
        XCTAssertLessThan(codex.minX, 140, "The first indicator stays at the leading edge")
        let vip = try XCTUnwrap(capture.frames["openVIPUsageButton"])
        let deepSeek = try XCTUnwrap(capture.frames["openDeepSeekUsageButton"])
        for (frame, title) in [
          (vip, VIPUsageFormatter.title(for: vipUsage.state)),
          (deepSeek, DeepSeekUsageFormatter.title(for: deepSeekUsage.state)),
        ] {
          let textWidth = (title as NSString).size(withAttributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
          ]).width
          XCTAssertGreaterThanOrEqual(frame.width, textWidth + 30, "Every amount digit fits")
        }
        if count <= 1 {
          XCTAssertEqual(codex.minY, vip.minY, accuracy: 0.5)
          XCTAssertEqual(codex.minY, deepSeek.minY, accuracy: 0.5)
          // An even split of 368 pt minus two 8 pt gaps rounds to 117/118 pt.
          XCTAssertEqual(codex.width, vip.width, accuracy: 1)
          XCTAssertEqual(codex.width, deepSeek.width, accuracy: 1)
        }
        XCTAssertEqual(codex.minY, vip.minY, accuracy: 0.5)
        XCTAssertEqual(codex.minY, deepSeek.minY, accuracy: 0.5)
        XCTAssertEqual(codex.height, 32, accuracy: 0.5)
        let name = "\(appearance.rawValue)-home-\(count)-windows"
        try save(bitmap, to: directory.appendingPathComponent("\(name).png"))
        let frames = capture.frames.mapValues { NSStringFromRect($0) }
        let data = try JSONSerialization.data(
          withJSONObject: frames, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: directory.appendingPathComponent("\(name)-frames.json"))
      }
    }
  }

  #if DEBUG
    func testFocusTimerKeepsItsFrameWhenRunningInBothLanguages() throws {
      let suite = "PulseFocusTimerRender.\(UUID())"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      let localTasks = LocalTaskController(
        store: LocalTaskStore(
          fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))
      let usage = UsageController(provider: InactiveSettingsProvider())
      let timer = FocusTimerController()
      let root = home(
        defaults: defaults, localTasks: localTasks, usage: usage, vipUsage: usage,
        deepSeekUsage: usage, pages: PopoverPageController(), focusTimer: timer)
      for language in ["en", "zh-Hans"] {
        try PulseLocalization.$previewLanguage.withValue(language) {
          let capture = HeaderFrameCapture()
          let view = root.overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
            GeometryReader { proxy in
              HeaderFrameCaptureView(frames: anchors.mapValues { proxy[$0] }, capture: capture)
            }
            .allowsHitTesting(false)
          }
          _ = try render(NSHostingView(rootView: view), appearance: .aqua)
          let idle = try XCTUnwrap(capture.frames["focusTimerButton"])
          timer.start()
          defer { timer.cancel() }
          _ = try render(NSHostingView(rootView: view), appearance: .aqua)
          let running = try XCTUnwrap(capture.frames["focusTimerButton"])
          XCTAssertEqual(idle.minX, running.minX, accuracy: 0.5, language)
          XCTAssertEqual(idle.width, running.width, accuracy: 0.5, language)
          XCTAssertEqual(idle.height, running.height, accuracy: 0.5, language)
        }
      }
    }
  #endif

  func testEnabledGeminiCardFitsAndItsDetailsRenderInBothAppearances() async throws {
    let suite = "PulseGeminiRender.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let localTasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))
    let usage = UsageController(provider: RenderSnapshotProvider(snapshot: codexSnapshot(count: 1)))
    let vip = UsageController(
      provider: RenderSnapshotProvider(
        snapshot: moneySnapshot(provider: "88vip", amount: "104.22", currency: "USD")))
    let deepSeek = UsageController(
      provider: RenderSnapshotProvider(
        snapshot: moneySnapshot(provider: "deepseek", amount: "42.68", currency: "CNY")))
    let gemini = UsageController(
      provider: RenderSnapshotProvider(
        snapshot: UsageSnapshot(
          providerID: "antigravity", fetchedAt: .now,
          metrics: zip(AntigravityQuotaBucket.allCases, [71, 84, 99]).map { bucket, percent in
            .quota(
              QuotaWindow(
                durationMinutes: bucket.durationMinutes, remainingPercent: percent, resetsAt: .now,
                bucketID: bucket.rawValue, displayNameKey: bucket.displayNameKey))
          })))
    for controller in [usage, vip, deepSeek, gemini] { await controller.refresh() }

    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      let pages = PopoverPageController()
      let root = home(
        defaults: defaults, localTasks: localTasks, usage: usage, vipUsage: vip,
        deepSeekUsage: deepSeek, pages: pages, antigravityUsage: gemini)
      let capture = HeaderFrameCapture()
      let host = NSHostingView(
        rootView: root.overlayPreferenceValue(ProviderHeaderBoundsKey.self) { anchors in
          GeometryReader { proxy in
            HeaderFrameCaptureView(frames: anchors.mapValues { proxy[$0] }, capture: capture)
          }
          .allowsHitTesting(false)
        })
      _ = try render(host, appearance: appearance)
      let card = try XCTUnwrap(capture.frames["openAntigravityUsageButton"])
      let codex = try XCTUnwrap(capture.frames["openUsageButton"])
      let vip = try XCTUnwrap(capture.frames["openVIPUsageButton"])
      let deepSeek = try XCTUnwrap(capture.frames["openDeepSeekUsageButton"])
      XCTAssertEqual(codex.minY, vip.minY, accuracy: 0.5)
      XCTAssertEqual(codex.minY, deepSeek.minY, accuracy: 0.5)
      XCTAssertEqual(codex.minY, card.minY, accuracy: 0.5)
      XCTAssertGreaterThanOrEqual(vip.width, codex.width)
      let divider = try XCTUnwrap(capture.frames["providerDivider"])
      XCTAssertGreaterThan(divider.maxY, card.maxY)
      XCTAssertLessThanOrEqual(divider.maxY, 100)
      XCTAssertGreaterThanOrEqual(card.minX, PulseDesignTokens.contentInset - 0.5)
      XCTAssertLessThanOrEqual(
        card.maxX, HomeView.popoverSize.width - PulseDesignTokens.contentInset)
      XCTAssertEqual(card.height, 32, accuracy: 0.5)
      XCTAssertNotNil(Bundle.main.url(forResource: "AntigravityColorIcon", withExtension: "png"))
      for id in ["openUsageButton", "openVIPUsageButton", "openDeepSeekUsageButton"] {
        let other = try XCTUnwrap(capture.frames[id])
        XCTAssertFalse(card.intersects(other), id)
      }
      pages.showUsage(.antigravity)
      let bitmap = try render(NSHostingView(rootView: root), appearance: appearance)
      XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
    }
  }

  func testDeepSeekStatesUsageAndSettingsRenderInBothAppearances() async throws {
    let suite = "PulseDeepSeekStates.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = URL(fileURLWithPath: "/tmp/PulseDeepSeekRender", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let localTasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: directory.appendingPathComponent("unused-\(UUID()).json")))
    let usage = UsageController(provider: RenderSnapshotProvider(snapshot: codexSnapshot(count: 1)))
    let vip = UsageController(
      provider: RenderSnapshotProvider(
        snapshot: moneySnapshot(
          provider: "88vip", amount: "104.22", currency: "USD")))
    await usage.refresh()
    await vip.refresh()
    var multiCurrency = moneySnapshot(provider: "deepseek", amount: "42.68", currency: "CNY")
    multiCurrency = UsageSnapshot(
      providerID: multiCurrency.providerID, fetchedAt: multiCurrency.fetchedAt,
      metrics: multiCurrency.metrics + [.balance(amount: Decimal(string: "3.21")!, currency: "USD")]
    )
    let states: [(String, UsageController)] =
      [
        ("loading", UsageController(provider: RenderSnapshotProvider(snapshot: multiCurrency))),
        ("CNY-and-USD", UsageController(provider: RenderSnapshotProvider(snapshot: multiCurrency))),
        (
          "USD",
          UsageController(
            provider: RenderSnapshotProvider(
              snapshot: moneySnapshot(
                provider: "deepseek", amount: "104.22", currency: "USD")))
        ),
      ]
      + [
        DeepSeekUsageError.missingAPIKey, .invalidCredentials, .rateLimited, .networkUnavailable,
        .timedOut, .invalidResponse,
      ].map { error in
        (String(describing: error), UsageController(provider: RenderErrorProvider(error: error)))
      }
    for (name, controller) in states where name != "loading" { await controller.refresh() }
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      for (name, controller) in states {
        for page in [PopoverPage.home, .usage(.deepSeek), .tagManagement] {
          let pages = PopoverPageController()
          switch page {
          case .home: break
          case .usage(let provider): pages.showUsage(provider)
          case .clipTask: pages.showClipTask()
          case .tagManagement: pages.showTagManagement()
          case .quickCopy: pages.showQuickCopy()
          }
          let host = NSHostingView(
            rootView: home(
              defaults: defaults, localTasks: localTasks, usage: usage, vipUsage: vip,
              deepSeekUsage: controller, pages: pages))
          let bitmap = try render(host, appearance: appearance)
          XCTAssertEqual(
            Double(bitmap.pixelsWide) * HomeView.popoverSize.height,
            Double(bitmap.pixelsHigh) * HomeView.popoverSize.width, accuracy: 1)
          for point in [(2, 2), (bitmap.pixelsWide - 2, bitmap.pixelsHigh - 2)] {
            XCTAssertEqual(
              try XCTUnwrap(bitmap.colorAt(x: point.0, y: point.1)).alphaComponent, 1,
              accuracy: 0.01)
          }
          if ["CNY-and-USD", "USD", "missingAPIKey", "invalidCredentials"].contains(name) {
            try save(
              bitmap,
              to: directory.appendingPathComponent(
                "\(appearance.rawValue)-\(name)-\(pageName(page)).png"))
          }
        }
      }
      // Settings evidence uses its real independent-window dimensions.
      let settings = SettingsView(
        config: AppConfig(defaults: defaults, loginItemService: RenderLoginItems()),
        deepSeekConfiguration: DeepSeekConfiguration(secretStore: RenderSecrets()),
        vipConfiguration: VIPConfiguration(secretStore: RenderSecrets()),
        localTasks: localTasks,
        updates: makeInactiveUpdateController(defaults: defaults),
        destination: .providers, onBack: {}, onDeepSeekCredentialsChanged: {},
        onVIPCredentialsChanged: {}, onQuit: {})
      let host = NSHostingView(
        rootView: settings.background(Color(nsColor: .windowBackgroundColor)))
      host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
      host.frame = NSRect(origin: .zero, size: SettingsWindowController.contentSize)
      host.layoutSubtreeIfNeeded()
      let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: bitmap)
      try save(
        bitmap,
        to: directory.appendingPathComponent("\(appearance.rawValue)-settings-all-controls.png"))
    }
  }

  func testClipSettingsRendersDetectedAndUnavailableStatesInBothAppearances() async throws {
    let suite = "PulseClipSettingsRender.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let directory = URL(fileURLWithPath: "/tmp/PulseDeepSeekRender", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let config = AppConfig(defaults: defaults, loginItemService: RenderLoginItems())
    let usage = UsageController(provider: InactiveSettingsProvider())
    let localTasks = LocalTaskController(
      store: LocalTaskStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).json")))
    let catalog = CodexModelCatalog(
      binaryPath: "/Applications/Codex.app/Contents/Resources/codex-cli/bin/codex",
      models: [
        CodexModelInfo(
          id: "gpt-6.3-astra",
          displayName: "GPT-6.3-Astra",
          description: "Our most capable and intuitive model.",
          isDefault: true,
          defaultReasoningEffort: "medium",
          supportedReasoningEfforts: [
            CodexReasoningOption(effort: "low", description: "Fast responses"),
            CodexReasoningOption(effort: "max", description: "Maximum reasoning depth"),
            CodexReasoningOption(effort: "persistent", description: "Keep working"),
          ])
      ],
      configuredModel: "gpt-6.3-astra",
      configuredEffort: "max")
    let detected = ClipController(
      defaults: defaults,
      support: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-support"),
      downloads: FileManager.default.temporaryDirectory,
      live: true,
      modelCatalog: RenderCatalogReader(result: .success(catalog)))
    await detected.refreshCodexModelsIfNeeded()
    let unavailableDefaultsSuite = "PulseClipSettingsUnavailable.\(UUID())"
    let unavailableDefaults = try XCTUnwrap(UserDefaults(suiteName: unavailableDefaultsSuite))
    defer { unavailableDefaults.removePersistentDomain(forName: unavailableDefaultsSuite) }
    let failingClips = ClipController(
      defaults: unavailableDefaults,
      support: FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-fail"),
      downloads: FileManager.default.temporaryDirectory,
      live: true,
      modelCatalog: RenderCatalogReader(result: .failure(CodexUsageError.binaryNotFound)))
    await failingClips.refreshCodexModelsIfNeeded()

    for (stateName, clips) in [("detected", detected), ("unavailable", failingClips)] {
      for appearance in [NSAppearance.Name.aqua, .darkAqua] {
        let view = SettingsView(
          config: config,
          deepSeekConfiguration: DeepSeekConfiguration(secretStore: RenderSecrets()),
          vipConfiguration: VIPConfiguration(secretStore: RenderSecrets()),
          localTasks: localTasks,
          updates: makeInactiveUpdateController(defaults: defaults),
          destination: .clips,
          onDeepSeekCredentialsChanged: {},
          onVIPCredentialsChanged: {},
          onQuit: {},
          usage: usage,
          vipUsage: usage,
          deepSeekUsage: usage,
          clips: clips)
        let host = NSHostingView(rootView: view)
        host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
        host.frame = NSRect(origin: .zero, size: SettingsWindowController.contentSize)
        host.layoutSubtreeIfNeeded()
        // Allow ClipSettingsView's .task auto-detection retry to settle if triggered.
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        XCTAssertGreaterThan(bitmap.pixelsHigh, 0)
        try save(
          bitmap,
          to: directory.appendingPathComponent("\(appearance.rawValue)-clip-settings-\(stateName).png"))
      }
    }
  }

  private func home(
    defaults: UserDefaults, localTasks: LocalTaskController, usage: UsageController,
    vipUsage: UsageController, deepSeekUsage: UsageController, pages: PopoverPageController,
    antigravityUsage: UsageController? = nil, focusTimer: FocusTimerController? = nil
  ) -> HomeView {
    let deepSeekConfiguration = DeepSeekConfiguration(secretStore: RenderSecrets())
    let vipConfiguration = VIPConfiguration(secretStore: RenderSecrets())
    let config = AppConfig(defaults: defaults, loginItemService: RenderLoginItems())
    config.setAntigravityEnabled(antigravityUsage != nil)
    deepSeekConfiguration.refresh()
    vipConfiguration.refresh()
    return HomeView(
      config: config,
      usage: usage, vipUsage: vipUsage, deepSeekUsage: deepSeekUsage,
      deepSeekConfiguration: deepSeekConfiguration,
      vipConfiguration: vipConfiguration,
      localTasks: localTasks,
      updates: makeInactiveUpdateController(defaults: defaults),
      pages: pages, onDeepSeekCredentialsChanged: {}, onVIPCredentialsChanged: {},
      onQuit: {},
      clips: ClipController.production(defaults: defaults, live: false),
      focusTimer: focusTimer ?? FocusTimerController(),
      antigravityUsage: antigravityUsage ?? UsageController(provider: InactiveSettingsProvider()),
      quickCopy: QuickCopyController(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("PulseToolbarTest.json"),
        writeToClipboard: { _ in false }))
  }

  private func render<Content: View>(
    _ host: NSHostingView<Content>, appearance: NSAppearance.Name,
    height: CGFloat = HomeView.popoverSize.height
  ) throws -> NSBitmapImageRep {
    host.appearance = try XCTUnwrap(NSAppearance(named: appearance))
    host.frame = NSRect(x: 0, y: 0, width: HomeView.popoverSize.width, height: height)
    host.layoutSubtreeIfNeeded()
    let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    return bitmap
  }

  private func save(_ bitmap: NSBitmapImageRep, to url: URL) throws {
    try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: url)
  }

  private func pageName(_ page: PopoverPage) -> String {
    switch page {
    case .home: "home"
    case .usage: "usage"
    case .clipTask: "clip"
    case .tagManagement: "tags"
    case .quickCopy: "quick copy"
    }
  }

  private func codexSnapshot(count: Int) -> UsageSnapshot {
    UsageSnapshot(
      providerID: "codex", fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
      metrics: (0..<count).map { index in
        .quota(
          QuotaWindow(
            durationMinutes: index == 0 ? 300 : 10_080 * index,
            remainingPercent: index == 0 ? 100 : 72, resetsAt: nil))
      })
  }

  private func moneySnapshot(provider: String, amount: String, currency: String) -> UsageSnapshot {
    UsageSnapshot(
      providerID: provider, fetchedAt: Date(timeIntervalSince1970: 1_800_000_000),
      metrics: [.balance(amount: Decimal(string: amount)!, currency: currency)])
  }
}

@MainActor
private final class HeaderFrameCapture {
  var frames: [String: CGRect] = [:]
}

private struct HeaderFrameCaptureView: NSViewRepresentable {
  let frames: [String: CGRect]
  let capture: HeaderFrameCapture
  func makeNSView(context: Context) -> NSView {
    capture.frames = frames
    return NSView()
  }
  func updateNSView(_ nsView: NSView, context: Context) { capture.frames = frames }
}

private struct RenderSnapshotProvider: UsageProviding {
  let snapshot: UsageSnapshot
  func fetch() async throws -> UsageSnapshot { snapshot }
}

private struct RenderCatalogReader: CodexModelCatalogReading {
  let result: Result<CodexModelCatalog, Error>
  func readModelCatalog() async throws -> CodexModelCatalog { try result.get() }
}

private struct RenderErrorProvider: UsageProviding {
  let error: DeepSeekUsageError
  func fetch() async throws -> UsageSnapshot { throw error }
}

private struct RenderSecrets: SecretStoring {
  func read(account: String) throws -> String? { "synthetic-render-key" }
  func save(_ secret: String, account: String) throws {}
  func delete(account: String) throws {}
}

@MainActor
private final class RenderLoginItems: LoginItemManaging {
  var status: LoginItemStatus { .notRegistered }
  func setEnabled(_ enabled: Bool) throws {}
}
