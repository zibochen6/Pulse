import Foundation
import XCTest

@testable import Pulse

final class PulseLocalizationTests: XCTestCase {
  func testBothLanguagesContainTheSameNonemptyTranslationsAndFormatArguments() throws {
    let english = try table("en")
    let chinese = try table("zh-Hans")
    XCTAssertGreaterThan(english.count, 200)
    XCTAssertEqual(Set(english.keys), Set(chinese.keys))
    for (key, source) in english {
      let translated = try XCTUnwrap(chinese[key], key)
      XCTAssertFalse(translated.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, key)
      XCTAssertEqual(try placeholders(in: source), try placeholders(in: translated), key)
    }
  }

  func testChineseDynamicStatusPreservesProviderAndUserSuppliedText() throws {
    let chinese = try localizedBundle("zh-Hans")
    XCTAssertEqual(PulseLocalization.string("Save and verify", bundle: chinese), "保存并验证")
    XCTAssertEqual(
      PulseLocalization.format("Connect %@", "DeepSeek", bundle: chinese), "连接 DeepSeek")
    XCTAssertEqual(
      PulseLocalization.format("Edit task: %@", "原样保留 100% 🚀", bundle: chinese),
      "编辑任务：原样保留 100% 🚀")
    XCTAssertEqual(
      PulseLocalization.format(
        "Restore the last deleted task (%lld available)", 12, bundle: chinese),
      "恢复最近删除的任务（还可撤销 12 项）")
  }

  func testUnknownSourceFallsBackWithoutTranslatingUserData() throws {
    let english = try localizedBundle("en")
    XCTAssertEqual(
      PulseLocalization.string("A user’s unchanged task 🌱", bundle: english),
      "A user’s unchanged task 🌱")
    XCTAssertEqual(PulseLocalization.string("Todo", bundle: english), "Todo")
  }

  func testFocusControlsAndErrorsAreTranslated() throws {
    let chinese = try table("zh-Hans")
    XCTAssertEqual(chinese["Focus sounds"], "专注声音")
    XCTAssertEqual(chinese["Rainfall"], "沉浸雨声")
    XCTAssertEqual(chinese["Background volume"], "背景音量")
    XCTAssertEqual(chinese["Restore default rain"], "恢复默认雨声")
    XCTAssertEqual(chinese["Completion sound"], "结束音效")
    XCTAssertEqual(chinese["Preview"], "试听")
    XCTAssertEqual(
      PulseLocalization.format(
        "Background audio, %@", "100% Coffee.wav", bundle: try localizedBundle("zh-Hans")),
      "背景音频，100% Coffee.wav")
    XCTAssertEqual(
      chinese["This audio file can’t be played. Choose another file."],
      "无法播放这个音频文件，请选择其他文件。")
  }

  func testGeminiQuotaLabelsDistinguishBothWeeklyBuckets() throws {
    let english = try localizedBundle("en")
    let chinese = try localizedBundle("zh-Hans")
    for (bucket, translation) in zip(
      AntigravityQuotaBucket.allCases, ["Gemini 5 小时额度", "Gemini 每周额度", "Gemini 4 Argon 每周额度"])
    {
      XCTAssertEqual(
        PulseLocalization.string(bucket.displayNameKey, bundle: english), bucket.displayNameKey)
      XCTAssertEqual(PulseLocalization.string(bucket.displayNameKey, bundle: chinese), translation)
    }
  }

  func testTodayTaskCopyKeepsUserTextAndPendingCount() throws {
    let chinese = try localizedBundle("zh-Hans")
    XCTAssertEqual(PulseLocalization.string("Today Tasks", bundle: chinese), "今日待办")
    XCTAssertEqual(
      PulseLocalization.format("Remove from Today: %@", "阅读 100% 📖", bundle: chinese),
      "移出今日待办：阅读 100% 📖")
    XCTAssertEqual(
      PulseLocalization.format("%lld changes waiting to sync", 3, bundle: chinese),
      "3 项改动待同步")
  }

  func testListDeletionCopyExplainsCascadeAndSessionUndoInBothLanguages() throws {
    let chinese = try localizedBundle("zh-Hans")
    XCTAssertEqual(
      PulseLocalization.format("Delete “%@” and its %lld tasks?", "工作 100%", 12, bundle: chinese),
      "删除“工作 100%”列表及其中的 12 项任务？")
    XCTAssertEqual(
      PulseLocalization.format("Delete “%@” and its %lld tasks?", "Empty", 0, bundle: chinese),
      "删除“Empty”列表及其中的 0 项任务？")
    XCTAssertEqual(
      PulseLocalization.format("Delete “%@” and its %lld task?", "Work", 1, bundle: chinese),
      "删除“Work”列表及其中的 1 项任务？")
    XCTAssertEqual(
      PulseLocalization.string(
        "The entire list will be deleted. Undo keeps the last 20 deletions until Pulse quits.",
        bundle: chinese), "整个列表将被删除。退出 Pulse 前，可撤销最近 20 次删除。")
    XCTAssertEqual(
      PulseLocalization.format(
        "Restore the last deleted list and its tasks (%lld available)", 3, bundle: chinese),
      "恢复最近删除的列表及其任务（还可撤销 3 项）")
    XCTAssertEqual(
      PulseLocalization.string("Continue current edit", bundle: chinese), "继续当前编辑")
    XCTAssertEqual(
      PulseLocalization.string(
        "You are editing another task. Save or cancel that edit first; this list’s draft will be kept.",
        bundle: chinese), "你正在编辑另一项任务。请先保存或取消当前编辑；此列表的草稿会保留。")
    for language in ["en", "zh-Hans"] {
      let strings = try table(language)
      XCTAssertNil(strings["Remove “%@”? %lld tasks will move to Todo."])
      XCTAssertNotEqual(strings["Undo task deletion"], strings["Undo list deletion"])
      XCTAssertNotNil(
        strings[
          "This list changed since it was deleted. Resolve the conflict before trying Undo again."])
    }
  }

  func testArchiveCompletedCopyMatchesInBothLanguages() throws {
    let chinese = try localizedBundle("zh-Hans")
    XCTAssertEqual(PulseLocalization.string("Archive done", bundle: chinese), "归档已完成")
    XCTAssertEqual(PulseLocalization.string("Undo archive", bundle: chinese), "撤销归档")
    XCTAssertEqual(
      PulseLocalization.format("Archived %lld tasks", 4, bundle: chinese), "已归档 4 项")
    XCTAssertEqual(
      PulseLocalization.format(
        "Archive %lld completed tasks (keeping %lld daily repeating)", 3, 1, bundle: chinese),
      "归档已完成的 3 项到日记（保留 1 项每日重复）")
    XCTAssertEqual(
      PulseLocalization.format(
        "Restore %lld archived tasks from “%@” (%lld available)", 4, "工作", 2, bundle: chinese),
      "恢复已归档的 4 项（来自“工作”，共 2 条可撤销）")
    XCTAssertEqual(
      PulseLocalization.string("Daily Note Completion Sync", bundle: chinese),
      "同步已完成待办到日记")
  }

  private func localizedBundle(_ language: String) throws -> Bundle {
    let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
    return try XCTUnwrap(Bundle(path: path))
  }

  private func table(_ language: String) throws -> [String: String] {
    let bundle = try localizedBundle(language)
    let url = try XCTUnwrap(bundle.url(forResource: "Localizable", withExtension: "strings"))
    let data = try Data(contentsOf: url)
    return try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String])
  }

  private func placeholders(in value: String) throws -> [String] {
    let regex = try NSRegularExpression(pattern: "%[0-9]*\\$?(?:lld|ld|d|@|f)")
    let string = value as NSString
    return regex.matches(in: value, range: NSRange(location: 0, length: string.length))
      .map { string.substring(with: $0.range) }.sorted()
  }
}
