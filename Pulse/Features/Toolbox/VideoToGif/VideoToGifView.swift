import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoToGifView: View {
  @ObservedObject var controller: VideoToGifController
  @Environment(\.pulseReduceMotion) private var reduceMotion

  @State private var isDropTargeted = false
  @State private var saveError: String?

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      presetBar

      ZStack {
        content
          .frame(maxWidth: .infinity, maxHeight: .infinity)

        if isDropTargeted {
          dropOverlay
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .contentShape(Rectangle())
      .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted, perform: handleDrop)

      if let saveError {
        PulseErrorBanner(message: saveError) {
          Button("Dismiss") { self.saveError = nil }
        }
      }

      if let engineNotice {
        Text(engineNotice)
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
      }
    }
    .onDisappear {
      controller.clearCopyFeedback()
    }
  }

  private var presetBar: some View {
    HStack(spacing: 6) {
      ForEach(GifCompressionPreset.allCases) { preset in
        PulsePillTab(
          title: preset.title,
          isSelected: controller.preset == preset
        ) {
          controller.selectPreset(preset)
        }
        .fixedSize()
        .accessibilityIdentifier("videoToGifPreset.\(preset.rawValue)")
      }
      Spacer(minLength: 8)
      VStack(alignment: .trailing, spacing: 1) {
        Text(controller.preset.specLabel)
          .font(.system(size: PulseDesignTokens.caption, weight: .semibold))
          .foregroundStyle(PulseDesignTokens.ink)
          .monospacedDigit()
        Text(controller.preset.summary)
          .font(.system(size: 11))
          .foregroundStyle(PulseDesignTokens.muted)
          .lineLimit(1)
      }
      .layoutPriority(1)
    }
  }

  @ViewBuilder
  private var content: some View {
    switch controller.phase {
    case .idle:
      idleDropZone
    case .converting(let sourceName, let stage, let progress):
      convertingCard(sourceName: sourceName, stage: stage, progress: progress)
    case .completed(let result):
      completedView(result: result)
    case .failed(let sourceName, let message):
      VStack(spacing: 12) {
        PulseErrorBanner(message: failedMessage(sourceName: sourceName, message: message)) {
          if controller.currentSourceURL != nil {
            Button("Retry") { controller.retry() }
          }
          Button("Choose video…", action: chooseVideo)
        }
        idleDropZone
      }
    }
  }

  private var idleDropZone: some View {
    let shape = RoundedRectangle(cornerRadius: PulseDesignTokens.cornerLarge)
    return VStack(spacing: 12) {
      Image(systemName: "film.stack")
        .font(.system(size: 34, weight: .light))
        .foregroundStyle(PulseDesignTokens.accent)
        .accessibilityHidden(true)

      VStack(spacing: 4) {
        Text("Drop a video here to convert to GIF")
          .font(.system(size: 16, weight: .semibold))
          .foregroundStyle(PulseDesignTokens.ink)
        Text("Supports MP4, MOV, MKV, WebM, and GIF")
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
      }

      Button("Choose video…", action: chooseVideo)
        .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
        .accessibilityIdentifier("chooseVideoForGifButton")
        .padding(.top, 4)
    }
    .padding(28)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .pulsePaper()
    .overlay {
      shape.strokeBorder(
        PulseDesignTokens.accent.opacity(0.45),
        style: StrokeStyle(lineWidth: 1.5, dash: [6, 5])
      )
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
    .accessibilityIdentifier("videoToGifDropZone")
  }

  private func convertingCard(
    sourceName: String, stage: GifConversionStage, progress: Double?
  ) -> some View {
    VStack(spacing: 16) {
      Image(systemName: "sparkles.rectangle.stack")
        .font(.system(size: 28, weight: .medium))
        .foregroundStyle(PulseDesignTokens.accent)
        .accessibilityHidden(true)

      VStack(spacing: 4) {
        Text(verbatim: sourceName)
          .font(.system(size: PulseDesignTokens.label, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.middle)
        Text(stage.title)
          .font(.system(size: PulseDesignTokens.caption))
          .foregroundStyle(PulseDesignTokens.muted)
          .pulseContentFeedback(stage)
      }

      HStack(spacing: 10) {
        if let progress {
          ProgressView(value: min(1, max(0, progress)))
            .progressViewStyle(.linear)
          Text(verbatim: "\(Int((min(1, max(0, progress)) * 100).rounded()))%")
            .font(.system(size: PulseDesignTokens.caption, weight: .semibold))
            .monospacedDigit()
            .frame(width: 38, alignment: .trailing)
        } else {
          ProgressView()
            .controlSize(.small)
        }
      }
      .frame(maxWidth: 320)

      Button("Cancel") { controller.cancel() }
        .buttonStyle(PulseActionButtonStyle())
        .accessibilityIdentifier("cancelGifConversionButton")
    }
    .padding(28)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .pulsePaper()
    .accessibilityIdentifier("videoToGifConvertingCard")
  }

  private func completedView(result: GifConversionResult) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      ZStack(alignment: .bottomTrailing) {
        AnimatedGifPreviewView(url: result.outputURL, animates: !reduceMotion)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(10)
          .pulsePaper(PulseDesignTokens.secondarySurface)
          .onDrag {
            NSItemProvider(object: result.outputURL as NSURL)
          }

        Text("Drag preview to share")
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(PulseDesignTokens.muted)
          .padding(.horizontal, 8)
          .padding(.vertical, 4)
          .background(PulseDesignTokens.surface.opacity(0.9), in: Capsule())
          .padding(10)
          .allowsHitTesting(false)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)

      metricsRow(result: result)

      HStack(spacing: 8) {
        Button {
          controller.revealInFinder()
        } label: {
          Label("Show in Finder", systemImage: "folder")
        }
        .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
        .accessibilityIdentifier("revealGifInFinderButton")

        GifCopyButton(copied: controller.copied) { controller.copyOutput() }

        Button("Save As…") {
          saveAs(result: result)
        }
        .buttonStyle(PulseActionButtonStyle())
        .accessibilityIdentifier("saveGifAsButton")

        Spacer(minLength: 0)

        Button("New video…", action: chooseVideo)
          .buttonStyle(PulseActionButtonStyle())
          .accessibilityIdentifier("newVideoForGifButton")
      }
    }
    .accessibilityIdentifier("videoToGifCompletedView")
  }

  private func metricsRow(result: GifConversionResult) -> some View {
    HStack(spacing: 10) {
      VStack(alignment: .leading, spacing: 2) {
        Text(verbatim: result.outputURL.lastPathComponent)
          .font(.system(size: PulseDesignTokens.label, weight: .semibold))
          .lineLimit(1)
          .truncationMode(.middle)
          .textSelection(.enabled)
        Text(
          verbatim:
            "\(formatBytes(result.sourceSize)) → \(formatBytes(result.outputSize)) · \(result.outputWidth)×\(result.outputHeight) · \(formatFPS(result.fps)) fps · \(formatDuration(result.duration))"
        )
        .font(.system(size: PulseDesignTokens.caption))
        .foregroundStyle(PulseDesignTokens.muted)
        .monospacedDigit()
      }
      Spacer(minLength: 8)
      if let delta = result.sizeDeltaPercent {
        let smaller = delta <= 0
        let label = smaller ? "\(delta)%" : "+\(delta)%"
        Text(verbatim: label)
          .font(.system(size: PulseDesignTokens.caption, weight: .bold))
          .monospacedDigit()
          .foregroundStyle(smaller ? PulseDesignTokens.success : PulseDesignTokens.warning)
          .padding(.horizontal, 9)
          .padding(.vertical, 4)
          .background(
            (smaller ? PulseDesignTokens.success : PulseDesignTokens.warning).opacity(0.14),
            in: Capsule())
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 9)
    .pulsePaper()
  }

  private var dropOverlay: some View {
    let shape = RoundedRectangle(cornerRadius: PulseDesignTokens.cornerLarge)
    return VStack(spacing: 8) {
      Image(systemName: "arrow.down.circle.fill")
        .font(.system(size: 30))
        .foregroundStyle(PulseDesignTokens.accent)
      Text("Drop video to convert to GIF")
        .font(.system(size: 16, weight: .semibold))
        .foregroundStyle(PulseDesignTokens.ink)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(PulseDesignTokens.accent.opacity(0.12), in: shape)
    .overlay {
      shape.strokeBorder(
        PulseDesignTokens.accent,
        style: StrokeStyle(lineWidth: 2, dash: [7, 5])
      )
    }
    .allowsHitTesting(false)
  }

  private var engineNotice: String? {
    if !controller.hasFFmpeg {
      return PulseLocalization.string(
        "FFmpeg not found. Using built-in macOS encoder with basic compression.")
    }
    if !controller.hasGifsicle {
      return PulseLocalization.string(
        "Gifsicle not found. Using FFmpeg palette optimization without lossy post-compression.")
    }
    return nil
  }

  private func failedMessage(sourceName: String?, message: String) -> String {
    guard let sourceName, !sourceName.isEmpty else { return message }
    return "\(sourceName): \(message)"
  }

  private func formatBytes(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: max(0, bytes), countStyle: .file)
  }

  private func formatFPS(_ fps: Double) -> String {
    fps.rounded() == fps ? String(Int(fps)) : String(format: "%.1f", fps)
  }

  private func formatDuration(_ seconds: Double) -> String {
    let clamped = max(0, seconds)
    if clamped < 60 {
      return String(format: "%.1fs", clamped)
    }
    let total = Int(clamped.rounded())
    return String(format: "%d:%02d", total / 60, total % 60)
  }

  private func chooseVideo() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    panel.allowedContentTypes = VideoToGifFormat.allowedContentTypes
    let handle: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK, let url = panel.url else { return }
      controller.convert(url: url, reuseOutput: false)
    }
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window, completionHandler: handle)
    } else {
      panel.begin(completionHandler: handle)
    }
  }

  private func saveAs(result: GifConversionResult) {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.gif]
    panel.canCreateDirectories = true
    panel.nameFieldStringValue = result.outputURL.lastPathComponent
    panel.directoryURL = result.outputURL.deletingLastPathComponent()
    let handle: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK, let url = panel.url else { return }
      do {
        try controller.saveCopy(to: url)
        saveError = nil
      } catch {
        saveError = error.localizedDescription
      }
    }
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window, completionHandler: handle)
    } else {
      panel.begin(completionHandler: handle)
    }
  }

  private func handleDrop(providers: [NSItemProvider]) -> Bool {
    let fileProviders = providers.filter {
      $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
    }
    guard !fileProviders.isEmpty else { return false }

    let group = DispatchGroup()
    let collector = DroppedURLCollector()

    for provider in fileProviders {
      group.enter()
      provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
        defer { group.leave() }
        if let data = item as? Data,
          let url = URL(dataRepresentation: data, relativeTo: nil)
        {
          collector.append(url)
        } else if let url = item as? URL {
          collector.append(url)
        } else if let nsurl = item as? NSURL, let url = nsurl as URL? {
          collector.append(url)
        } else if let string = item as? String, let url = URL(string: string), url.isFileURL {
          collector.append(url)
        }
      }
    }

    group.notify(queue: .main) {
      let urls = collector.urls
      guard !urls.isEmpty else { return }
      controller.handleDroppedURLs(urls)
    }
    return true
  }
}

struct GifCopyButton: View {
  let copied: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      // Both localized labels contribute their size, keeping Save As and the preview still.
      ZStack {
        Label("Copy GIF", systemImage: "doc.on.doc")
          .opacity(copied ? 0 : 1)
        Label("Copied", systemImage: "checkmark")
          .foregroundStyle(copied ? PulseDesignTokens.success : PulseDesignTokens.ink)
          // Animate the tint only. Cross-fading the two different titles produces double text.
          .pulseContentFeedback(copied)
          .opacity(copied ? 1 : 0)
      }
    }
    .buttonStyle(PulseActionButtonStyle())
    .accessibilityLabel(Text("Copy GIF"))
    .accessibilityValue(copied ? Text("Copied") : Text(""))
    .accessibilityIdentifier("copyGifButton")
  }
}

private final class DroppedURLCollector: @unchecked Sendable {
  private let lock = NSLock()
  private var storage: [URL] = []

  func append(_ url: URL) {
    lock.lock()
    storage.append(url)
    lock.unlock()
  }

  var urls: [URL] {
    lock.lock()
    defer { lock.unlock() }
    return storage
  }
}

struct AnimatedGifPreviewView: NSViewRepresentable {
  let url: URL
  let animates: Bool

  func makeNSView(context: Context) -> NSImageView {
    let imageView = NSImageView()
    imageView.imageScaling = .scaleProportionallyDown
    imageView.imageAlignment = .alignCenter
    imageView.animates = animates
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    imageView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    imageView.setContentHuggingPriority(.defaultLow, for: .horizontal)
    imageView.setContentHuggingPriority(.defaultLow, for: .vertical)
    imageView.unregisterDraggedTypes()
    loadImage(into: imageView)
    return imageView
  }

  func updateNSView(_ imageView: NSImageView, context: Context) {
    imageView.animates = animates
    if context.coordinator.loadedURL != url {
      context.coordinator.loadedURL = url
      loadImage(into: imageView)
    }
  }

  func makeCoordinator() -> Coordinator { Coordinator(loadedURL: url) }

  private func loadImage(into imageView: NSImageView) {
    if let data = try? Data(contentsOf: url), let image = NSImage(data: data) {
      imageView.image = image
    } else {
      imageView.image = NSImage(contentsOf: url)
    }
  }

  final class Coordinator {
    var loadedURL: URL
    init(loadedURL: URL) { self.loadedURL = loadedURL }
  }
}
