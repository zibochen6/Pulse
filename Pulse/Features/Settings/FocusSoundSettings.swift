import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct FocusSoundSettings: View {
  @ObservedObject var config: AppConfig
  @ObservedObject var audio: FocusAudioController

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Focus sounds")
        .font(.system(size: PulseDesignTokens.label, weight: .semibold))
        .accessibilityAddTraits(.isHeader)
      sourceRow
      volumeRow
      Divider()
      chimeRow
      if let message = audio.errorMessage {
        PulseErrorBanner(message: message, accessibilityIdentifier: "focusAudioError") {
          Button("Dismiss") { audio.clearError() }
        }
      }
    }
    .font(.system(size: PulseDesignTokens.footnote))
    .onDisappear { audio.stopPreview() }
  }

  private var sourceRow: some View {
    let hasSource = audio.customName != nil || audio.hasDefault
    let name =
      audio.customName
      ?? PulseLocalization.string(audio.hasDefault ? "Rainfall" : "No background audio")
    let symbol = audio.customName == nil && audio.hasDefault ? "cloud.rain.fill" : "waveform"
    return HStack(spacing: 10) {
      PulseBusyGlyph(isBusy: audio.isImporting) {
        Image(systemName: symbol).font(.system(size: 15, weight: .medium))
      }
      .foregroundStyle(hasSource ? PulseDesignTokens.accent : PulseDesignTokens.muted)
      .frame(width: 32, height: 32)
      .background(
        hasSource ? PulseDesignTokens.mintPaper : PulseDesignTokens.secondarySurface,
        in: RoundedRectangle(cornerRadius: 9)
      )
      .accessibilityHidden(true)
      Text(verbatim: name)
        .font(.system(size: PulseDesignTokens.label, weight: .medium))
        .lineLimit(1).truncationMode(.middle)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(name)
        .accessibilityLabel(Text(verbatim: PulseLocalization.format("Background audio, %@", name)))
        .accessibilityIdentifier("focusAudioSource")
      if audio.customName != nil && audio.hasDefault {
        Button {
          audio.restoreDefault()
        } label: {
          Label("Restore default rain", systemImage: "arrow.uturn.backward")
            .foregroundStyle(PulseDesignTokens.accent)
        }
        .buttonStyle(.borderless)
        .fixedSize()
        .padding(.leading, 4)
        .accessibilityIdentifier("focusAudioRestore")
      }
      Button(action: chooseAudio) {
        Text(LocalizedStringKey(hasSource ? "Change…" : "Choose local audio…"))
      }
      .buttonStyle(PulseActionButtonStyle())
      .fixedSize()
      .accessibilityLabel("Choose local audio…")
      .accessibilityIdentifier("focusAudioChoose")
    }
    .disabled(audio.isImporting)
  }

  private var volumeRow: some View {
    let value = Text(Double(config.focusVolumePercent) / 100, format: .percent)
    return HStack(spacing: 12) {
      Text("Background volume").fixedSize().accessibilityHidden(true)
      Slider(
        value: Binding(
          get: { Double(config.focusVolumePercent) },
          set: { config.setFocusVolumePercent(Int($0.rounded())) }),
        in: 0...100
      ) {
        Text("Background volume")
      }
      .labelsHidden()
      .accessibilityLabel("Background volume")
      .accessibilityValue(value)
      .accessibilityIdentifier("focusVolumeSlider")
      value.monospacedDigit()
        .foregroundStyle(PulseDesignTokens.muted)
        .frame(width: 44, alignment: .trailing)
        .accessibilityHidden(true)
    }
  }

  private var chimeRow: some View {
    let available = FocusChime.available
    return HStack(spacing: 10) {
      Text("Completion sound").accessibilityHidden(true)
      Spacer(minLength: 0)
      Picker(
        "Completion sound",
        selection: Binding(
          get: { available.contains(config.focusChime) ? config.focusChime : .glass },
          set: { config.setFocusChime($0) })
      ) {
        ForEach(available, id: \.self) { sound in
          Text(verbatim: sound.rawValue).tag(sound)
        }
      }
      .labelsHidden().pickerStyle(.menu)
      .frame(width: 120)
      .accessibilityIdentifier("focusChimePicker")
      Button {
        audio.preview()
      } label: {
        Label("Preview", systemImage: "play.fill")
      }
      .buttonStyle(PulseActionButtonStyle())
      .accessibilityIdentifier("focusChimePreview")
    }
  }

  private func chooseAudio() {
    guard !audio.isImporting, PulseRuntimeServices().permitsLiveAccess else { return }
    let panel = NSOpenPanel()
    panel.title = PulseLocalization.string("Choose local audio…")
    panel.message = PulseLocalization.string("Pulse keeps a copy on this Mac for offline playback.")
    panel.allowedContentTypes = [.audio]
    panel.allowsMultipleSelection = false
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    let finish: (NSApplication.ModalResponse) -> Void = { response in
      guard response == .OK, let url = panel.url else { return }
      audio.importAudio(url)
    }
    if let window = NSApp.keyWindow {
      panel.beginSheetModal(for: window, completionHandler: finish)
    } else {
      panel.begin(completionHandler: finish)
    }
  }
}
