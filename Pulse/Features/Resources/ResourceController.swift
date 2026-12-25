import AppKit
import Combine

struct ResourceHistory {
  private(set) var frames: [ResourceFrame] = []

  mutating func append(_ frame: ResourceFrame) {
    if let last = frames.last, last.id >= frame.id { return }
    if frame.id >= 300_000 {
      let cutoff = frame.id - 300_000
      let expired = frames.prefix { $0.id <= cutoff }.count
      if expired > 0 { frames.removeFirst(expired) }
    }
    frames.append(frame)
  }
}

@MainActor
final class ResourceController: ObservableObject {
  @Published private(set) var latest: ResourceFrame?
  @Published private(set) var action: ResourceAction?
  @Published private(set) var liveRequest = 0
  private var samples = ResourceHistory()
  var history: [ResourceFrame] { samples.frames }
  private let sampler = ResourceSampler()
  private var sampling: Task<Void, Never>?
  private var resetTask: Task<Void, Never>?
  private var checking: Task<Void, Never>?
  let allowsLiveAccess: Bool
  private var visible = false
  private var enabled = false
  private var policy = ResourceAlertPolicy()
  private let send: (ResourceProcess, Bool) -> String?
  private let exited: (ResourceProcess) -> Bool
  private let protection: (ResourceProcess) -> String?

  init(
    preview: [ResourceFrame]? = nil,
    send: (@MainActor (ResourceProcess, Bool) -> String?)? = nil,
    exited: ((ResourceProcess) -> Bool)? = nil,
    protection: @escaping @MainActor (ResourceProcess) -> String? = ResourceTermination.restriction
  ) {
    let live =
      preview == nil && ProcessInfo.processInfo.environment["PULSE_DISABLE_LIVE_USAGE"] != "1"
    allowsLiveAccess = live
    self.send =
      send ?? { target, force in
        live ? ResourceTermination.request(target, force: force) : "Protected process"
      }
    self.exited = exited ?? { live && ResourceTermination.hasExited($0) }
    self.protection = protection
    for frame in preview ?? [] { samples.append(frame) }
    latest = samples.frames.last
  }

  func showLive() {
    liveRequest &+= 1
  }

  func setVisible(_ visible: Bool) {
    if !visible && self.visible { showLive() }
    self.visible = visible
  }

  func enableAlerts(_ enabled: Bool) {
    self.enabled = enabled
    policy.resetDuration()
  }

  func start() {
    guard allowsLiveAccess, sampling == nil else { return }
    sampling = Task { [weak self, sampler, resetTask] in
      await resetTask?.value
      while !Task.isCancelled {
        let applications = Self.applications()
        let frame = await sampler.sample(applications: applications)
        guard let self, !Task.isCancelled else { break }
        self.accept(frame)
        try? await Task.sleep(for: .seconds(self.visible ? 1 : 3))
      }
    }
  }

  func accept(_ frame: ResourceFrame) {
    samples.append(frame)
    latest = frame
    if case .unresponsive(let target) = action {
      if exited(target) {
        action = .exited(target.displayName)
      } else if live(target.id).map(target.matchesLive) != true {
        action = .failed("Process identity could not be verified.")
      }
    }
    if allowsLiveAccess && enabled { policy.update(frame)?.deliver() }
  }

  func stop() {
    sampling?.cancel()
    sampling = nil
    policy.resetDuration()
    dismissAction()
    resetTask = Task { [sampler] in await sampler.reset() }
  }

  private static func applications() -> [Int32: ResourceApplication] {
    var result: [Int32: ResourceApplication] = [:]
    for app in NSWorkspace.shared.runningApplications {
      guard app.activationPolicy != .prohibited, let url = app.executableURL,
        let name = app.localizedName, app.processIdentifier > 0
      else { continue }
      result[app.processIdentifier] = ResourceApplication(
        name: name, bundleID: app.bundleIdentifier, path: url.path)
    }
    return result
  }

  func live(_ id: ResourceIdentity) -> ResourceProcess? {
    latest?.processes.first { $0.id == id }
  }

  func restriction(_ target: ResourceProcess) -> String? {
    protection(target)
  }

  func request(_ target: ResourceProcess, force: Bool) {
    if case .waiting = action { return }
    if force {
      guard case .unresponsive(let original) = action,
        original.id == target.id, original.path == target.path
      else { return }
    }
    dismissAction()
    guard let current = live(target.id), target.matchesLive(current) else {
      action = .failed("Process identity could not be verified.")
      return
    }
    if let reason = protection(current) ?? send(current, force) {
      action = .failed(reason)
      return
    }
    action = .waiting(current)
    checking = Task { [weak self] in
      for _ in 0..<20 {
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled, let self else { return }
        if self.exited(current) {
          self.action = .exited(current.displayName)
          return
        }
      }
      self?.action =
        force ? .failed("Could not confirm that the process exited.") : .unresponsive(current)
    }
  }

  func dismissAction() {
    checking?.cancel()
    checking = nil
    action = nil
  }
}
