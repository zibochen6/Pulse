import SwiftUI

struct ToolboxView: View {
  @ObservedObject var config: AppConfig
  @ObservedObject var presentation: ToolboxPresentation
  @ObservedObject var videoToGif: VideoToGifController
  var resources = ResourceController()
  @Environment(\.pulseHasNativeBackdrop) private var hasNativeBackdrop
  @Environment(\.pulseHasWindowTitlebar) private var hasWindowTitlebar
  @Environment(\.pulseReduceMotion) private var reduceMotion

  var body: some View {
    let paperOpacity = PulseDesignTokens.paperOpacity(
      transparencyPercent: hasNativeBackdrop ? config.effectiveWindowTransparencyPercent : 0)
    HStack(spacing: 0) {
      sidebar
      Rectangle().fill(PulseDesignTokens.border).frame(width: 1)
      switch presentation.selectedTool {
      case .resources:
        ResourceMonitorView(controller: resources)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      case .videoToGif:
        videoContent
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .overlay(alignment: .top) {
      if hasWindowTitlebar {
        Rectangle().fill(PulseDesignTokens.border.opacity(0.65)).frame(height: 1)
      }
    }
    .background(
      PulseDesignTokens.background.opacity(paperOpacity), ignoresSafeAreaEdges: .all
    )
    .environment(\.pulsePaperOpacity, paperOpacity)
    .foregroundStyle(PulseDesignTokens.ink)
    .tint(PulseDesignTokens.accent)
  }

  private var sidebar: some View {
    VStack(spacing: 7) {
      Image(systemName: "wrench.and.screwdriver")
        .font(.system(size: 18, weight: .semibold))
        .foregroundStyle(PulseDesignTokens.ink)
        .frame(width: 42, height: 42)
        .background(PulseDesignTokens.surface, in: Circle())
        .overlay { Circle().strokeBorder(PulseDesignTokens.ink, lineWidth: 1) }
        .padding(.bottom, 9)
        .accessibilityHidden(true)

      ForEach(ToolboxTool.allCases) { tool in
        let selected = presentation.selectedTool == tool
        Button {
          presentation.selectedTool = tool
        } label: {
          VStack(spacing: 3) {
            Image(systemName: tool.symbol)
              .font(.system(size: 16, weight: .medium))
              .foregroundStyle(PulseDesignTokens.ink)
              .frame(width: 36, height: 36)
              .background(
                selected ? PulseDesignTokens.selectedFill : PulseDesignTokens.secondarySurface,
                in: Circle()
              )
              .animation(reduceMotion ? nil : PulseDesignTokens.hoverAnimation, value: selected)
              .accessibilityHidden(true)
            Text(tool.title)
              .font(.system(size: 11, weight: .semibold))
              .foregroundStyle(selected ? PulseDesignTokens.ink : PulseDesignTokens.muted)
              .multilineTextAlignment(.center)
          }
          .frame(maxWidth: .infinity)
        }
        .buttonStyle(PulseSidebarButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("toolboxTool.\(tool.rawValue)")
      }

      Spacer()

      Button {
        presentation.isPinnedOnTop.toggle()
      } label: {
        VStack(spacing: 3) {
          Image(systemName: presentation.isPinnedOnTop ? "pin.fill" : "pin")
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(
              presentation.isPinnedOnTop ? PulseDesignTokens.accent : PulseDesignTokens.muted
            )
            .frame(width: 32, height: 32)
            .background(
              presentation.isPinnedOnTop
                ? PulseDesignTokens.selectedFill : PulseDesignTokens.secondarySurface,
              in: Circle()
            )
            .animation(
              reduceMotion ? nil : PulseDesignTokens.hoverAnimation,
              value: presentation.isPinnedOnTop
            )
            .accessibilityHidden(true)
          Text(
            PulseLocalization.string(presentation.isPinnedOnTop ? "Pinned" : "Pin window")
          )
          .font(.system(size: 11, weight: .medium))
          .foregroundStyle(
            presentation.isPinnedOnTop ? PulseDesignTokens.ink : PulseDesignTokens.muted
          )
          .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
      }
      .buttonStyle(PulseSidebarButtonStyle())
      .help(
        PulseLocalization.string(
          presentation.isPinnedOnTop
            ? "Keep window above others" : "Pin window above other apps")
      )
      .accessibilityLabel(
        PulseLocalization.string(presentation.isPinnedOnTop ? "Unpin window" : "Pin window")
      )
      .accessibilityValue(
        PulseLocalization.string(presentation.isPinnedOnTop ? "Pinned" : "Not pinned")
      )
      .accessibilityIdentifier("toolboxPinButton")
    }
    .padding(.horizontal, 8)
    .padding(.vertical, 18)
    .frame(width: 108)
  }

  private var videoContent: some View {
    let tool = ToolboxTool.videoToGif
    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 6) {
        Text(tool.title)
          .font(.system(size: PulseDesignTokens.displayTitle, weight: .bold))
          .tracking(-0.6)
          .accessibilityAddTraits(.isHeader)
        Text(tool.subtitle)
          .font(.system(size: 13))
          .foregroundStyle(PulseDesignTokens.muted)
          .fixedSize(horizontal: false, vertical: true)
        Rectangle().fill(PulseDesignTokens.border).frame(height: 1)
          .padding(.top, 6)
      }
      .padding(.horizontal, 24)
      .padding(.top, hasWindowTitlebar ? 18 : 24)
      .padding(.bottom, 16)

      PopoverContentTransition(page: tool) {
        VideoToGifView(controller: videoToGif)
          .padding(.horizontal, 24)
          .padding(.bottom, 24)
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .foregroundStyle(PulseDesignTokens.ink)
  }
}
