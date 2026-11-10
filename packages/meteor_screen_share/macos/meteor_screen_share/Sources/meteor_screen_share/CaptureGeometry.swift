import CoreGraphics

/// A size in whole pixels.
struct PixelSize: Equatable {
  var width: Int
  var height: Int
}

/// A part of a frame in whole pixels, from its top left corner.
struct PixelRect: Equatable {
  var x: Int
  var y: Int
  var width: Int
  var height: Int
}

/// The sizes a capture works with. Video encoders take even sizes only, so
/// everything here is even.
enum CaptureGeometry {
  /// Frames no larger than this are sent as they are; a larger screen is
  /// scaled down to fit, as the others in the call could not make out more
  /// at the bit rate a share is sent with.
  static let limit = PixelSize(width: 2560, height: 1440)

  /// The size of the frames to ask the system for: that of the content in
  /// pixels, scaled down, keeping its shape, to fit [limit].
  static func frameSize(
    content: CGSize,
    scale: CGFloat,
    limit: PixelSize = limit
  ) -> PixelSize {
    let width = max(content.width * scale, 2)
    let height = max(content.height * scale, 2)
    let shrink = min(1, CGFloat(limit.width) / width, CGFloat(limit.height) / height)
    return PixelSize(width: even(width * shrink), height: even(height * shrink))
  }

  /// The part of a frame of [frame] pixels that [content] takes: `nil` when
  /// it fills the frame, or when there is too little of it to send.
  static func crop(content: CGRect, in frame: PixelSize) -> PixelRect? {
    let x = evenFloor(content.minX)
    let y = evenFloor(content.minY)
    let width = min(evenFloor(content.width), evenFloor(CGFloat(frame.width - x)))
    let height = min(evenFloor(content.height), evenFloor(CGFloat(frame.height - y)))
    guard width >= 2, height >= 2 else { return nil }
    let crop = PixelRect(x: x, y: y, width: width, height: height)
    return crop == PixelRect(x: 0, y: 0, width: frame.width, height: frame.height) ? nil : crop
  }

  private static func evenFloor(_ length: CGFloat) -> Int {
    max(Int(length.rounded(.down)) / 2 * 2, 0)
  }

  private static func even(_ length: CGFloat) -> Int {
    max(evenFloor(length), 2)
  }
}
