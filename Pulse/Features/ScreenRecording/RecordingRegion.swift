import CoreGraphics

/// AppKit frames use global points and a bottom-left origin. Capture rects use
/// display-local points and a top-left origin. Only encoder sizes are in pixels.
struct RecordingDisplayGeometry: Equatable {
  let id: CGDirectDisplayID
  let frame: CGRect
  let scale: CGFloat
  var rotation: Double = 0

  var pixelSize: CGSize { CGSize(width: frame.width * scale, height: frame.height * scale) }

  func matches(_ layout: [Self]) -> Bool {
    layout.contains(self)
  }
}

struct RecordingRegion: Equatable {
  let sourceRect: CGRect
  let pixelSize: CGSize

  init?(selection: CGRect, on display: RecordingDisplayGeometry) {
    let frame = display.frame
    let scale = display.scale
    guard scale.isFinite, scale > 0, !selection.isEmpty, frame.contains(selection) else {
      return nil
    }
    // Never round outwards, even if a crop reaches a fractional backing pixel.
    // Keep the video dimensions even for the hardware encoder.
    let left = ceil((selection.minX - frame.minX) * scale)
    let top = ceil((frame.maxY - selection.maxY) * scale)
    let right = floor((selection.maxX - frame.minX) * scale)
    let bottom = floor((frame.maxY - selection.minY) * scale)
    let width = floor((right - left) / 2) * 2
    let height = floor((bottom - top) / 2) * 2
    guard width.isFinite, height.isFinite, width >= 16, height >= 16 else { return nil }
    sourceRect = CGRect(
      x: left / scale, y: top / scale, width: width / scale, height: height / scale)
    pixelSize = CGSize(width: width, height: height)
  }
}

/// Each overlay owns one editor. Dragging beyond its screen remains invalid
/// until the user brings the entire selection back inside the original screen.
struct RecordingRegionEditor {
  private enum Drag {
    case draw
    case move
    case resize(horizontal: CGFloat?, vertical: CGFloat?)
  }

  private var drag = Drag.draw
  private var anchor = CGPoint.zero
  private var original = CGRect.zero
  private(set) var selection = CGRect.zero

  mutating func begin(at point: CGPoint) {
    anchor = point
    original = selection
    guard !original.isEmpty, original.insetBy(dx: -6, dy: -6).contains(point) else {
      drag = .draw
      selection = .zero
      return
    }
    // On a grabbed edge keep the opposite edge fixed. A nil value leaves the
    // corresponding axis untouched so a side handle only changes one dimension.
    func fixedEdge(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat? {
      let radius = min(6, (high - low) / 3)
      if abs(value - low) <= radius { return high }
      if abs(value - high) <= radius { return low }
      return nil
    }
    let x = fixedEdge(point.x, original.minX, original.maxX)
    let y = fixedEdge(point.y, original.minY, original.maxY)
    drag = x == nil && y == nil ? .move : .resize(horizontal: x, vertical: y)
  }

  mutating func update(to point: CGPoint) {
    switch drag {
    case .draw:
      selection =
        CGRect(
          x: anchor.x, y: anchor.y, width: point.x - anchor.x, height: point.y - anchor.y
        ).standardized
    case .move:
      selection = original.offsetBy(dx: point.x - anchor.x, dy: point.y - anchor.y)
    case .resize(let x, let y):
      // Use pointer deltas so a click near a handle does not move the edge.
      let dx = point.x - anchor.x
      let dy = point.y - anchor.y
      selection =
        CGRect(
          x: x ?? original.minX, y: y ?? original.minY,
          width: x.map { ($0 == original.minX ? original.width : -original.width) + dx }
            ?? original.width,
          height: y.map { ($0 == original.minY ? original.height : -original.height) + dy }
            ?? original.height
        ).standardized
    }
  }
}
