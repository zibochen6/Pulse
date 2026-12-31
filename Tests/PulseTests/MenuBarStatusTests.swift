import AppKit
import Foundation
import XCTest

@testable import Pulse

@MainActor
final class MenuBarStatusTests: XCTestCase {
  private let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)

  func testAntigravityMenuIconIsBundledTemplateWithTransparentCorners() throws {
    let url = try XCTUnwrap(
      Bundle.main.url(forResource: "AntigravityMenuIcon", withExtension: "png"))
    let image = try XCTUnwrap(NSImage(contentsOf: url))
    let data = try XCTUnwrap(image.tiffRepresentation)
    let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
    XCTAssertEqual(bitmap.pixelsWide, 36)
    XCTAssertEqual(bitmap.pixelsHigh, 36)
    for (x, y) in [(0, 0), (35, 0), (0, 35), (35, 35)] {
      let corner = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
      XCTAssertLessThan(corner.alphaComponent, 0.01, "Corner (\(x), \(y)) must be transparent")
    }
  }

  func testIconLoaderReturns18PtTemplateImagesForAllMenuBarProviders() throws {
    for provider in MenuBarProvider.allCases {
      let image = try XCTUnwrap(MenuBarIconLoader.image(for: provider))
      XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
      XCTAssertTrue(image.isTemplate)
    }
  }

  func testFormatterResolvesCodexAndAntigravityStatesAndNames() {
    let codexSnapshot = UsageSnapshot(
      providerID: ProviderID.codex.rawValue,
      fetchedAt: fetchedAt,
      metrics: [.quota(QuotaWindow(durationMinutes: 300, remainingPercent: 84, resetsAt: nil))])
    let codex = MenuBarStatusFormatter.resolve(
      provider: .codex, showName: false, state: .success(codexSnapshot), isEnabled: true)
    XCTAssertEqual(codex.title, " 84%")
    XCTAssertTrue(codex.toolTip.contains("Codex"))

    let codexNamed = MenuBarStatusFormatter.resolve(
      provider: .codex, showName: true, state: .success(codexSnapshot), isEnabled: true)
    XCTAssertEqual(codexNamed.title, " Pulse 84%")

    let codexNoImage = MenuBarStatusFormatter.resolve(
      provider: .codex, showName: false, state: .loading, isEnabled: true, hasImage: false)
    XCTAssertEqual(codexNoImage.title, " Pulse …")

    let antiSnapshot = UsageSnapshot(
      providerID: ProviderID.antigravity.rawValue,
      fetchedAt: fetchedAt,
      metrics: [
        .quota(
          QuotaWindow(
            durationMinutes: 300, remainingPercent: 0, resetsAt: nil,
            bucketID: AntigravityQuotaBucket.fiveHour.rawValue)),
        .quota(
          QuotaWindow(
            durationMinutes: 10_080, remainingPercent: 95, resetsAt: nil,
            bucketID: AntigravityQuotaBucket.weekly.rawValue)),
      ])
    let anti = MenuBarStatusFormatter.resolve(
      provider: .antigravity, showName: false, state: .success(antiSnapshot), isEnabled: true)
    XCTAssertEqual(anti.title, " 0%")
    XCTAssertTrue(anti.toolTip.contains("Gemini"))

    let antiDisabled = MenuBarStatusFormatter.resolve(
      provider: .antigravity, showName: false, state: .success(antiSnapshot), isEnabled: false)
    XCTAssertEqual(antiDisabled.title, " --")
    XCTAssertTrue(antiDisabled.toolTip.contains("Gemini"))

    let antiFailure = MenuBarStatusFormatter.resolve(
      provider: .antigravity, showName: true, state: .failure("Network down"), isEnabled: true)
    XCTAssertEqual(antiFailure.title, " Pulse !")
    XCTAssertEqual(antiFailure.toolTip, "Network down")
  }

  func testAntigravityWeeklyOnlyDoesNotSubstituteFiveHourInMenuBar() {
    let weeklyOnly = UsageSnapshot(
      providerID: ProviderID.antigravity.rawValue,
      fetchedAt: fetchedAt,
      metrics: [
        .quota(
          QuotaWindow(
            durationMinutes: 10_080, remainingPercent: 88, resetsAt: nil,
            bucketID: AntigravityQuotaBucket.weekly.rawValue)),
        .quota(
          QuotaWindow(
            durationMinutes: 10_080, remainingPercent: 99, resetsAt: nil,
            bucketID: AntigravityQuotaBucket.argonWeekly.rawValue)),
      ])
    let presentation = MenuBarStatusFormatter.resolve(
      provider: .antigravity, showName: false, state: .success(weeklyOnly), isEnabled: true)
    XCTAssertEqual(presentation.title, " --")
  }
}
