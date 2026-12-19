import Combine
import Darwin
import Foundation

enum ClipPhase: String, Codable {
  case idle, starting, running, checking, completed, attention, failed, noClip

  var isActive: Bool { self == .starting || self == .running || self == .checking }

  var title: String {
    let key =
      switch self {
      case .idle: "Edit recording"
      case .starting: "Starting…"
      case .running: "Editing…"
      case .checking: "Checking results"
      case .completed: "Drafts verified"
      case .attention: "Needs attention"
      case .failed: "Editing stopped"
      case .noClip: "No new recording"
      }
    return PulseLocalization.string(key)
  }
}

struct ClipDraft: Codable, Equatable {
  var platform: String
  var status: String
  var detail: String
}

struct ClipActivity: Codable, Equatable {
  let at: TimeInterval
  let activity: String

  var title: String { PulseLocalization.string("clip." + activity) }

  // A stage is a position in the workflow. Retries may revisit an earlier stage.
  var stage: Int? {
    switch activity {
    case "fingerprint", "launch", "turn": 1
    case "normalizing", "sourceReady", "ingesting", "transcribing": 2
    case "transcriptReady", "planReady", "preflight", "preflightReady": 3
    case "rendering", "mediaReady", "covers", "packageReady", "deliveryReady", "auditing": 4
    case "drafting", "checkingDrafts": 5
    default: activity.hasPrefix("drafting.") ? 5 : nil
    }
  }
}

struct ClipSnapshot: Codable, Equatable {
  var id = UUID().uuidString
  var phase: ClipPhase = .idle
  var source = ""
  var started = Date.now.timeIntervalSince1970
  var updated = Date.now.timeIntervalSince1970
  var activity: String?
  var detail: String?
  var model: String?
  var effort: String?
  var folder: String?
  var review: String?
  var platforms: [ClipDraft] = []
  var recent: [ClipActivity]?

  static let stageCount = 5

  var elapsed: Int { max(0, Int(updated - started)) }

  var stage: Int? {
    if phase == .completed { return Self.stageCount }
    if phase == .idle || phase == .noClip { return nil }
    if let last = recent?.last(where: { $0.stage != nil }) { return last.stage }
    if let activity, let step = ClipActivity(at: updated, activity: activity).stage { return step }
    return phase.isActive ? 1 : nil
  }

  var stageLabel: String {
    guard let stage else { return "" }
    return PulseLocalization.format("Stage %lld of %lld", Int64(stage), Int64(Self.stageCount))
  }

  var activityTitle: String {
    PulseLocalization.string("clip." + (activity ?? "launch"))
  }

  var folderURL: URL? {
    guard let folder, FileManager.default.fileExists(atPath: folder) else { return nil }
    return URL(fileURLWithPath: folder, isDirectory: true)
  }

  var reviewURL: URL? {
    guard let review, let folderURL else { return nil }
    let url = URL(fileURLWithPath: review).resolvingSymlinksInPath()
    guard url.path.hasPrefix(folderURL.resolvingSymlinksInPath().path + "/"),
      url.pathExtension.lowercased() == "html", FileManager.default.fileExists(atPath: url.path)
    else { return nil }
    return url
  }
}

enum RecordingSelection {
  static func latest(in directory: URL, after cutoff: TimeInterval = 0) throws -> URL? {
    let keys: Set<URLResourceKey> = [
      .isRegularFileKey, .isSymbolicLinkKey, .addedToDirectoryDateKey, .contentModificationDateKey,
      .creationDateKey, .fileSizeKey,
    ]
    let entries = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
    var latest: (added: Date, modified: Date, url: URL)?
    for url in entries
    where url.lastPathComponent.range(
      of: #"^(rec_[0-9]+\.mp4|img_[0-9]+\.mov)$"#, options: [.regularExpression, .caseInsensitive]
    ) != nil {
      guard let values = try? url.resourceValues(forKeys: keys),
        values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0
      else { continue }
      let modified = values.contentModificationDate ?? .distantPast
      let added = values.addedToDirectoryDate ?? values.creationDate ?? modified
      guard added.timeIntervalSince1970 > cutoff else { continue }
      let candidate = (added, modified, url.lastPathComponent)
      if let latest, candidate <= (latest.added, latest.modified, latest.url.lastPathComponent) {
        continue
      }
      latest = (added, modified, url)
    }
    return latest?.url
  }
}

enum CodexCatalogState: Equatable {
  case idle
  case detecting
  case loaded(CodexModelCatalog)
  case unavailable(String)
}

@MainActor
final class ClipController: ObservableObject {
  static let defaultModel = "gpt-6.2-sol"
  static let efforts = ["low", "medium", "high", "xhigh", "max", "ultra", "persistent"]
  static let skill = ".agents/skills/talking-head-autoclip/SKILL.md"
  private static let doneResultKey = "clipDoneResultID"
  private static let modelKey = "clipModel"
  private static let effortKey = "clipEffort"

  @Published var workspace: String { didSet { defaults.set(workspace, forKey: "clipWorkspace") } }
  @Published var model: String {
    didSet {
      guard !isApplyingDetectedDefaults else { return }
      hasExplicitModelSelection = true
      defaults.set(model, forKey: Self.modelKey)
    }
  }
  @Published var effort: String {
    didSet {
      guard !isApplyingDetectedDefaults else { return }
      hasExplicitEffortSelection = true
      defaults.set(effort, forKey: Self.effortKey)
    }
  }
  @Published private(set) var snapshot = ClipSnapshot()
  @Published private(set) var catalogState: CodexCatalogState = .idle
  @Published private var doneResultID: String?
  private(set) var previousResult: ClipSnapshot?
  private let defaults: UserDefaults
  private let support: URL
  private let downloads: URL
  private let live: Bool
  private let tools: () throws -> (python: URL, codex: String)
  private let modelCatalog: (any CodexModelCatalogReading)?
  private var hasExplicitModelSelection: Bool
  private var hasExplicitEffortSelection: Bool
  private var isApplyingDetectedDefaults = false
  private var catalogGeneration = 0
  private var catalogTask: Task<CodexModelCatalog, Error>?
  private var permissionRequestedFor: String?
  private var worker: Process?
  private var polling: Task<Void, Never>?
  var onFinish: (ClipSnapshot) -> Void = { _ in }
  var requestNotifications: () -> Void = {}

  init(
    defaults: UserDefaults, support: URL, downloads: URL, live: Bool,
    tools: @escaping () throws -> (python: URL, codex: String) = {
      let python = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".talking-head-autoclip/venv/bin/python")
      return (python, try CodexBinaryLocator.resolveForLaunch())
    },
    modelCatalog: (any CodexModelCatalogReading)? = nil
  ) {
    self.defaults = defaults
    self.support = support
    self.downloads = downloads
    self.live = live
    self.tools = tools
    self.modelCatalog = modelCatalog
    hasExplicitModelSelection = defaults.string(forKey: Self.modelKey) != nil
    hasExplicitEffortSelection = defaults.string(forKey: Self.effortKey) != nil
    workspace = defaults.string(forKey: "clipWorkspace") ?? ""
    model = defaults.string(forKey: Self.modelKey) ?? Self.defaultModel
    effort = defaults.string(forKey: Self.effortKey) ?? "low"
    doneResultID = defaults.string(forKey: Self.doneResultKey)
  }

  static func production(defaults: UserDefaults, live: Bool) -> ClipController {
    let fm = FileManager.default
    let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    return ClipController(
      defaults: defaults, support: base.appendingPathComponent("Pulse/ClipJobs"),
      downloads: fm.urls(for: .downloadsDirectory, in: .userDomainMask)[0], live: live,
      modelCatalog: live ? CodexAppServerTransport() : nil)
  }

  var detectedCatalog: CodexModelCatalog? {
    if case .loaded(let catalog) = catalogState { return catalog }
    return nil
  }

  var availableModels: [CodexModelInfo] { detectedCatalog?.models ?? [] }

  func detectedModel(for id: String) -> CodexModelInfo? {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    return availableModels.first(where: { $0.id == trimmed })
  }

  func availableEfforts(for modelID: String) -> [CodexReasoningOption] {
    if let detected = detectedModel(for: modelID), !detected.supportedReasoningEfforts.isEmpty {
      return detected.supportedReasoningEfforts
    }
    return Self.efforts.map { CodexReasoningOption(effort: $0, description: "") }
  }

  func selectModel(_ newModel: String) {
    if model != newModel { model = newModel }
    let trimmed = newModel.trimmingCharacters(in: .whitespacesAndNewlines)
    let supported = availableEfforts(for: trimmed).map(\.effort)
    guard !supported.isEmpty, !supported.contains(effort) else { return }
    let preferred =
      detectedModel(for: trimmed)?.defaultReasoningEffort
      ?? (supported.contains("medium") ? "medium" : supported.first)
    if let preferred, supported.contains(preferred) {
      effort = preferred
    } else if let first = supported.first {
      effort = first
    }
  }

  func refreshCodexModelsIfNeeded(retryIfUnavailable: Bool = false) async {
    switch catalogState {
    case .idle:
      await refreshCodexModels()
    case .unavailable:
      if retryIfUnavailable { await refreshCodexModels() }
    case .detecting, .loaded:
      if let catalogTask { _ = try? await catalogTask.value }
    }
  }

  func refreshCodexModels(force: Bool = false) async {
    guard let modelCatalog else { return }
    if !force, let catalogTask {
      _ = try? await catalogTask.value
      return
    }
    if force {
      catalogTask?.cancel()
      catalogTask = nil
    }
    catalogGeneration += 1
    let generation = catalogGeneration
    catalogState = .detecting
    let task = Task { try await modelCatalog.readModelCatalog() }
    catalogTask = task
    do {
      let catalog = try await task.value
      guard generation == self.catalogGeneration else { return }
      catalogTask = nil
      catalogState = .loaded(catalog)
      applyDetectedDefaults(from: catalog)
    } catch is CancellationError {
      if generation == self.catalogGeneration { catalogTask = nil }
    } catch {
      guard generation == self.catalogGeneration else { return }
      catalogTask = nil
      catalogState = .unavailable(Self.catalogErrorMessage(for: error))
    }
  }

  private func applyDetectedDefaults(from catalog: CodexModelCatalog) {
    let currentTrimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
    if !hasExplicitModelSelection || currentTrimmed.isEmpty {
      if let defaultModel = preferredModel(in: catalog) {
        isApplyingDetectedDefaults = true
        model = defaultModel.id
        isApplyingDetectedDefaults = false
      }
    }

    let activeModelID = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let supported = availableEfforts(for: activeModelID).map(\.effort)
    guard !supported.isEmpty else { return }

    if !hasExplicitEffortSelection {
      if let resolved = preferredEffort(for: activeModelID, supported: supported, catalog: catalog)
      {
        isApplyingDetectedDefaults = true
        effort = resolved
        isApplyingDetectedDefaults = false
      }
    } else if !supported.contains(effort) {
      if let resolved = preferredEffort(for: activeModelID, supported: supported, catalog: catalog)
      {
        effort = resolved
      }
    }
  }

  private func preferredModel(in catalog: CodexModelCatalog) -> CodexModelInfo? {
    if let configured = catalog.configuredModel,
      let match = catalog.models.first(where: { $0.id == configured })
    {
      return match
    }
    return catalog.models.first(where: \.isDefault) ?? catalog.models.first
  }

  private func preferredEffort(
    for modelID: String, supported: [String], catalog: CodexModelCatalog
  ) -> String? {
    if modelID == catalog.configuredModel, let configured = catalog.configuredEffort,
      supported.contains(configured)
    {
      return configured
    }
    if let modelDefault = catalog.models.first(where: { $0.id == modelID })?
      .defaultReasoningEffort,
      supported.contains(modelDefault)
    {
      return modelDefault
    }
    return supported.contains("medium") ? "medium" : supported.first
  }

  private static func catalogErrorMessage(for error: Error) -> String {
    if let usageError = error as? CodexUsageError {
      switch usageError {
      case .serverExited:
        return PulseLocalization.string("Codex closed before returning available models.")
      case .serverRejected:
        return PulseLocalization.string(
          "Codex rejected the model list request. Check that you are signed in.")
      case .invalidResponse:
        return PulseLocalization.string("Codex returned model data Pulse could not read.")
      case .binaryNotFound, .invalidBinaryOverride, .launchFailed, .timeout, .noQuota:
        return usageError.userMessage
      }
    }
    return error.localizedDescription
  }

  var hasWorkspace: Bool {
    !workspace.isEmpty
      && FileManager.default.fileExists(
        atPath: URL(fileURLWithPath: workspace).appendingPathComponent(Self.skill).path)
  }

  var canMarkResultDone: Bool {
    snapshot.phase == .completed || snapshot.phase == .attention
  }

  var isResultDone: Bool { canMarkResultDone && snapshot.id == doneResultID }

  func markResultDone(id: String) {
    guard canMarkResultDone, snapshot.id == id, !isResultDone else { return }
    defaults.set(id, forKey: Self.doneResultKey)
    doneResultID = id
  }

  func restore() {
    guard live, let saved = readSnapshot() else { return }
    snapshot = saved
    if saved.folderURL != nil { previousResult = saved }
    if saved.phase.isActive {
      if isLocked {
        poll()
      } else {
        fail("The editing worker stopped. Open its files before retrying.")
        notifyOnce(snapshot)
      }
    } else {
      notifyOnce(saved)
    }
  }

  func start() {
    guard live, !snapshot.phase.isActive else { return }
    if isLocked {
      if let saved = readSnapshot(), saved.phase.isActive {
        snapshot = saved
      } else {
        snapshot = ClipSnapshot(phase: .starting)
      }
      poll()
      return
    }
    snapshot = ClipSnapshot(phase: .starting, model: model, effort: effort)
    guard hasWorkspace else {
      fail("Choose a workspace containing the editing skill.")
      return
    }
    let selected = model.trimmingCharacters(in: .whitespacesAndNewlines)
    let selectedEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
    let validEfforts = availableEfforts(for: selected).map(\.effort)
    guard !selected.isEmpty, validEfforts.contains(selectedEffort) else {
      fail("Choose a model and reasoning effort in Settings.")
      return
    }
    let cutoff = defaults.double(forKey: "clipIgnoreAddedThrough")
    let root = workspace
    let directory = downloads
    let shouldAwaitDetection =
      !hasExplicitModelSelection && modelCatalog != nil
      && (catalogState == .idle || catalogState == .detecting)
    let hadExplicitEffort = hasExplicitEffortSelection
    Task {
      do {
        var resolvedModel = selected
        var resolvedEffort = selectedEffort
        if shouldAwaitDetection {
          await refreshCodexModelsIfNeeded()
          if !hasExplicitModelSelection {
            let detectedID = model.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detectedID.isEmpty { resolvedModel = detectedID }
          }
          if !hadExplicitEffort && !hasExplicitEffortSelection {
            let detectedEffort = effort.trimmingCharacters(in: .whitespacesAndNewlines)
            let supported = availableEfforts(for: resolvedModel).map(\.effort)
            if supported.contains(detectedEffort) { resolvedEffort = detectedEffort }
          }
        }
        let supportedEfforts = availableEfforts(for: resolvedModel).map(\.effort)
        guard !resolvedModel.isEmpty, supportedEfforts.contains(resolvedEffort) else {
          fail("Choose a model and reasoning effort in Settings.")
          return
        }
        if snapshot.model != resolvedModel { snapshot.model = resolvedModel }
        if snapshot.effort != resolvedEffort { snapshot.effort = resolvedEffort }
        let recording = try await Task.detached(priority: .userInitiated) {
          try RecordingSelection.latest(in: directory, after: cutoff)
        }.value
        guard let recording else {
          snapshot.phase = .noClip
          return
        }
        try launch(recording, workspace: root, model: resolvedModel, effort: resolvedEffort)
      } catch {
        fail(error.localizedDescription)
      }
    }
  }

  private func launch(_ source: URL, workspace: String, model: String, effort: String) throws {
    snapshot.source = source.lastPathComponent
    let (python, binary) = try tools()
    let fm = FileManager.default
    guard fm.isExecutableFile(atPath: python.path) else {
      fail("Install the editing skill’s Python environment first.")
      return
    }
    guard let script = Bundle.main.url(forResource: "clip_worker", withExtension: "py") else {
      fail("The editing worker is missing.")
      return
    }
    try fm.createDirectory(at: support, withIntermediateDirectories: true)
    let process = Process()
    process.executableURL = python
    process.arguments = [
      "-I", script.path, "--workspace", workspace, "--source", source.path,
      "--codex", binary, "--support", support.path, "--model", model, "--effort", effort,
      "--id", snapshot.id, "--language", Bundle.main.preferredLocalizations.first ?? "en",
    ]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    process.standardInput = FileHandle.nullDevice
    try process.run()
    worker = process
    poll()
  }

  private func fail(_ message: String) {
    var failed = snapshot
    failed.phase = .failed
    failed.updated = Date.now.timeIntervalSince1970
    failed.detail = PulseLocalization.string(message)
    snapshot = failed
  }

  private func readSnapshot() -> ClipSnapshot? {
    guard let data = try? Data(contentsOf: support.appendingPathComponent("latest.json"))
    else { return nil }
    return try? JSONDecoder().decode(ClipSnapshot.self, from: data)
  }

  private var isLocked: Bool {
    let fd = open(support.appendingPathComponent("worker.lock").path, O_RDONLY)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    guard flock(fd, LOCK_SH | LOCK_NB) == 0 else { return errno == EWOULDBLOCK }
    flock(fd, LOCK_UN)
    return false
  }

  private func notifyOnce(_ result: ClipSnapshot) {
    guard defaults.string(forKey: "clipNotifiedID") != result.id else { return }
    defaults.set(result.id, forKey: "clipNotifiedID")
    onFinish(result)
  }

  private func poll() {
    polling?.cancel()
    polling = Task { [weak self] in
      while !Task.isCancelled {
        guard self?.refresh() == true else { return }
        try? await Task.sleep(for: .milliseconds(400))
      }
    }
  }

  private func refresh() -> Bool {
    let locked = isLocked
    if let process = worker, !process.isRunning, process.terminationStatus == EX_TEMPFAIL {
      worker = nil  // Another Pulse instance acquired the job lock first.
    }
    let alive = worker?.isRunning == true || locked
    if let saved = readSnapshot(),
      saved.id == snapshot.id || (worker == nil && (saved.phase.isActive || !locked))
    {
      if saved != snapshot { snapshot = saved }
      if saved.phase == .running, permissionRequestedFor != saved.id {
        permissionRequestedFor = saved.id
        requestNotifications()
      }
      if !saved.phase.isActive {
        if saved.folderURL != nil { previousResult = saved }
        notifyOnce(saved)
        worker = nil
        return false
      }
    }
    if !alive {
      fail("The editing worker stopped. Open its files before retrying.")
      worker = nil
      notifyOnce(snapshot)
      return false
    }
    return true
  }
}
