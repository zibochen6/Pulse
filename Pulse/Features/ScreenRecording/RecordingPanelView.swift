import SwiftUI

extension RecordingMode {
  fileprivate var title: String {
    switch self {
    case .display: PulseLocalization.string("Full Screen")
    case .window: PulseLocalization.string("Window")
    case .region: PulseLocalization.string("Region")
    }
  }

  fileprivate var symbol: String {
    switch self {
    case .display: "display"
    case .window: "macwindow"
    case .region: "rectangle.dashed"
    }
  }

  fileprivate var audioNote: String? {
    switch self {
    case .display: nil
    case .window: PulseLocalization.string("Audio may include other windows of this app.")
    case .region: PulseLocalization.string("Audio may include apps outside the selected region.")
    }
  }
}

struct RecordingPanelView: View {
  @ObservedObject var model: RecordingPanelModel

  var body: some View {
    VStack(spacing: 10) {
      switch model.phase {
      case .idle, .choosing:
        selection
      case .picking, .preparing, .saving:
        progress
      case .recording:
        active
      case .saved, .failed:
        result
      }
    }
    .font(.system(size: PulseDesignTokens.footnote, weight: .medium))
    .foregroundStyle(PulseDesignTokens.ink)
    .tint(PulseDesignTokens.accent)
    .padding(12)
    .frame(width: 420)
    .fixedSize(horizontal: false, vertical: true)
    .background(PulseDesignTokens.surface, in: shape)
    .overlay(shape.strokeBorder(PulseDesignTokens.border, lineWidth: 1))
  }

  private var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: PulseDesignTokens.cornerLarge, style: .continuous)
  }

  private var selection: some View {
    Group {
      HStack(spacing: 6) {
        ForEach(RecordingMode.allCases, id: \.self) { mode in
          let selected = model.mode == mode && model.sourceName != nil
          Button {
            model.pick(mode)
          } label: {
            Label(mode.title, systemImage: mode.symbol)
              .frame(maxWidth: .infinity)
          }
          .buttonStyle(RecordingButtonStyle(tone: selected ? .selected : .secondary))
          .accessibilityAddTraits(selected ? .isSelected : [])
          .accessibilityIdentifier("recordingMode." + mode.rawValue)
        }
        close
      }
      HStack(spacing: 8) {
        if let name = model.sourceName, let mode = model.mode {
          Text(verbatim: name)
            .lineLimit(1).truncationMode(.middle).help(name)
          Spacer(minLength: 0)
          Button {
            model.pick(mode)
          } label: {
            Label(PulseLocalization.string("Select Again"), systemImage: "arrow.clockwise")
              .foregroundStyle(PulseDesignTokens.accent)
          }
          .buttonStyle(.link)
          .fixedSize()
          .accessibilityIdentifier("reselectRecordingSource")
        } else {
          Text(verbatim: PulseLocalization.string("Select a screen, window, or region"))
            .foregroundStyle(PulseDesignTokens.muted)
          Spacer(minLength: 0)
        }
      }
      .padding(.horizontal, 5)
      .frame(minHeight: 18)
      audioNote
      if let message = model.message {
        explanation {
          Label(message, systemImage: "exclamationmark.triangle")
            .foregroundStyle(PulseDesignTokens.warning)
            .padding(.horizontal, 5)
        }
      }
      separator
      HStack(spacing: 6) {
        audio
        directory
        Button {
          model.start()
        } label: {
          Label(PulseLocalization.string("Start Recording"), systemImage: "record.circle")
        }
        .buttonStyle(RecordingButtonStyle(tone: .record))
        .fixedSize()
        .disabled(model.phase != .choosing || model.mode == nil || model.sourceName == nil)
        .accessibilityIdentifier("startRecordingButton")
      }
    }
  }

  private var separator: some View {
    PulseDesignTokens.border.frame(height: 1).accessibilityHidden(true)
  }

  private var audio: some View {
    let title = PulseLocalization.string(model.audioEnabled ? "System Audio" : "Muted")
    return Button {
      model.toggleAudio()
    } label: {
      HStack(spacing: 6) {
        Image(systemName: model.audioSymbol)
          .frame(width: 16)
        Text(verbatim: title)
      }
      .frame(minWidth: 108)
    }
    .buttonStyle(RecordingButtonStyle(tone: model.audioEnabled ? .audio : .secondary))
    .fixedSize()
    .help(model.audioAction)
    .accessibilityLabel(model.audioAction)
    .accessibilityValue(title)
    .accessibilityIdentifier("recordingAudioButton")
  }

  @ViewBuilder private var audioNote: some View {
    if model.audioEnabled, let note = model.mode?.audioNote {
      Label(note, systemImage: "info.circle")
        .font(.system(size: PulseDesignTokens.caption))
        .foregroundStyle(PulseDesignTokens.muted)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 4)
    }
  }

  private var directory: some View {
    let path = model.directory.path
    let components = model.directory.pathComponents
    let shortPath = components.count > 2 ? components.suffix(2).joined(separator: "/") : path
    let title = PulseLocalization.string("Choose recording folder")
    return Button {
      model.chooseDirectory()
    } label: {
      HStack(spacing: 5) {
        Image(systemName: "folder")
        ViewThatFits(in: .horizontal) {
          Text(verbatim: shortPath).fixedSize()
          Text(verbatim: model.directory.lastPathComponent)
            .lineLimit(1).truncationMode(.middle)
        }
        Image(systemName: "chevron.down")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(PulseDesignTokens.muted)
      }
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(RecordingButtonStyle(tone: .secondary))
    .help(title + "\n" + path)
    .accessibilityLabel(title)
    .accessibilityValue(path)
    .accessibilityIdentifier("recordingDirectoryButton")
  }

  private var progress: some View {
    let title =
      switch model.phase {
      case .saving: PulseLocalization.string("Saving…")
      case .picking: PulseLocalization.string("Select a screen, window, or region")
      default: PulseLocalization.string("Preparing…")
      }
    return HStack(spacing: 8) {
      PulseBusyGlyph(isBusy: true) { Image(systemName: "hourglass") }
        .frame(width: 20)
        .accessibilityHidden(true)
      Text(verbatim: title)
      Spacer(minLength: 0)
      close
    }
  }

  private var active: some View {
    Group {
      HStack(spacing: 8) {
        Image(systemName: "record.circle.fill")
          .foregroundStyle(PulseDesignTokens.destructive)
          .accessibilityHidden(true)
        Text(verbatim: PulseLocalization.string("Recording"))
          .fontWeight(.semibold).fixedSize()
        if let name = model.sourceName {
          Text(verbatim: name)
            .foregroundStyle(PulseDesignTokens.muted)
            .lineLimit(1).truncationMode(.middle).help(name)
        }
        Spacer(minLength: 0)
        close
      }
      audioNote
      HStack(spacing: 8) {
        audio
        Spacer(minLength: 0)
        if let shortcut = model.stopShortcut {
          Text(verbatim: shortcut)
            .foregroundStyle(PulseDesignTokens.muted)
        }
        Button {
          model.stop()
        } label: {
          Label(PulseLocalization.string("Stop Recording"), systemImage: "stop.fill")
        }
        .buttonStyle(RecordingButtonStyle(tone: .record))
        .help(model.stopAction)
        .accessibilityIdentifier("stopRecordingButton")
      }
    }
  }

  private var result: some View {
    let failed = model.phase == .failed
    let interrupted = !failed && model.message != nil
    let heading =
      failed ? "Recording Failed" : (interrupted ? "Recording Interrupted" : "Recording Saved")
    return Group {
      HStack(spacing: 8) {
        Image(
          systemName: failed || interrupted
            ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        )
        .foregroundStyle(
          failed
            ? PulseDesignTokens.destructive
            : (interrupted ? PulseDesignTokens.warning : PulseDesignTokens.success)
        )
        .font(.system(size: 16))
        .accessibilityHidden(true)
        Text(verbatim: PulseLocalization.string(heading))
          .font(.system(size: PulseDesignTokens.label, weight: .semibold))
          .accessibilityAddTraits(.isHeader)
        Spacer()
        close
      }
      if let message = model.message {
        explanation {
          Text(verbatim: message)
            .foregroundStyle(PulseDesignTokens.muted)
            .textSelection(.enabled)
        }
      }
      if let url = model.resultURL {
        Label(url.path, systemImage: "film")
          .frame(maxWidth: .infinity, alignment: .leading)
          .lineLimit(1).truncationMode(.middle)
          .foregroundStyle(PulseDesignTokens.muted)
          .help(url.path)
      }
      HStack(spacing: 8) {
        Spacer(minLength: 0)
        Button(PulseLocalization.string(failed ? "Try Again" : "Record Again")) { model.retry() }
          .buttonStyle(PulseActionButtonStyle())
          .accessibilityIdentifier("retryRecordingButton")
        if model.resultURL != nil {
          Button {
            model.reveal()
          } label: {
            Label(PulseLocalization.string("Show in Finder"), systemImage: "folder")
          }
          .buttonStyle(PulseActionButtonStyle(emphasis: .primary))
          .accessibilityIdentifier("revealRecordingButton")
        }
      }
    }
  }

  // System errors can contain multi-line file paths. Keep every line readable
  // without pushing the retry or reveal actions off the display.
  private func explanation(@ViewBuilder content: () -> some View) -> some View {
    let message = content()
      .frame(maxWidth: .infinity, alignment: .leading)
      .fixedSize(horizontal: false, vertical: true)
    return ViewThatFits(in: .vertical) {
      message
      ScrollView { message }
    }
    .frame(maxHeight: 144)
  }

  private var close: some View {
    let cancel = model.phase == .choosing || model.phase == .picking || model.phase == .preparing
    let title = PulseLocalization.string(cancel ? "Cancel" : "Close")
    return Button {
      model.cancel()
    } label: {
      Image(systemName: "xmark")
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(PulseDesignTokens.muted)
    }
    .buttonStyle(PulseIconButtonStyle(circular: true))
    .help(title + "  ⎋")
    .accessibilityLabel(title)
    .accessibilityIdentifier("closeRecordingButton")
  }
}

private struct RecordingButtonStyle: ButtonStyle {
  enum Tone { case secondary, selected, audio, record }
  let tone: Tone
  @Environment(\.isEnabled) private var enabled
  @State private var hovered = false
  @FocusState private var focused: Bool

  func makeBody(configuration: Configuration) -> some View {
    let shape = RoundedRectangle(cornerRadius: PulseDesignTokens.cornerSmall)
    let pressed = enabled && configuration.isPressed
    return configuration.label
      .padding(.horizontal, 9)
      .frame(height: 32)
      .foregroundStyle(ink)
      .background {
        shape.fill(fill)
          .overlay(
            shape.fill(
              pressed
                ? PulseDesignTokens.pressedFill
                : (hovered && enabled ? PulseDesignTokens.hoverFill : .clear))
          )
          .pulsePointerFeedback(isPressed: pressed, isHovered: hovered)
      }
      .contentShape(shape)
      .opacity(enabled ? 1 : 0.48)
      .pulseFocusAffordance(
        focused, shape: .roundedRectangle(cornerRadius: PulseDesignTokens.cornerSmall)
      )
      .focusable(true)
      .focused($focused)
      .pulseDisableSystemFocusRing()
      .onHover { hovered = $0 }
  }

  private var ink: Color {
    switch tone {
    case .record: PulseDesignTokens.surface
    case .audio: PulseDesignTokens.accent
    default: PulseDesignTokens.ink
    }
  }

  private var fill: Color {
    switch tone {
    case .record: PulseDesignTokens.destructive
    case .selected: PulseDesignTokens.selectedFill
    case .audio: PulseDesignTokens.mintPaper
    case .secondary: PulseDesignTokens.secondarySurface
    }
  }
}
