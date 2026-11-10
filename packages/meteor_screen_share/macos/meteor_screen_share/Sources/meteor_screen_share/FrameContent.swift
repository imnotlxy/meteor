import CoreGraphics
import Foundation
import ScreenCaptureKit

/// What a frame's attachments tell of where the content is in it.
struct FrameContent: Equatable {
  /// The content in the frame, in points.
  var rect: CGRect

  /// Pixels of the screen for each point.
  var pointScale: CGFloat

  /// How much the system scaled the content to fit the frame.
  var contentScale: CGFloat

  init(rect: CGRect, pointScale: CGFloat, contentScale: CGFloat) {
    self.rect = rect
    self.pointScale = pointScale
    self.contentScale = contentScale
  }

  init?(_ info: [SCStreamFrameInfo: Any]) {
    guard
      let rectValue = info[.contentRect] as? NSDictionary,
      let rect = CGRect(dictionaryRepresentation: rectValue as CFDictionary),
      let pointScale = info[.scaleFactor] as? CGFloat,
      let contentScale = info[.contentScale] as? CGFloat
    else { return nil }
    self.init(rect: rect, pointScale: pointScale, contentScale: contentScale)
  }

  /// Whether the attachments are those of a frame with a new picture.
  static func isComplete(_ info: [SCStreamFrameInfo: Any]) -> Bool {
    (info[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:)) == .complete
  }

  /// The frame size that fits the content as it is now.
  var frameSize: PixelSize? {
    guard contentScale > 0 else { return nil }
    return CaptureGeometry.frameSize(
      content: CGSize(width: rect.width / contentScale, height: rect.height / contentScale),
      scale: pointScale
    )
  }

  /// The part of the frame the content takes, in pixels.
  var rectInFrame: CGRect {
    CGRect(
      x: rect.minX * pointScale,
      y: rect.minY * pointScale,
      width: rect.width * pointScale,
      height: rect.height * pointScale
    )
  }
}

/// What to do with one frame.
struct FramePlan: Equatable {
  /// The frame size to ask the system for from now on, when the content
  /// has changed its size.
  var ask: PixelSize?

  /// The part of the frame to send, or `nil` for all of it.
  var crop: PixelRect?

  /// For a frame of [buffer] pixels that came with [content], when the
  /// system was last asked for frames of [asked]: frames come at the size
  /// asked for until it is asked for another.
  init(content: FrameContent?, buffer: PixelSize, asked: PixelSize) {
    let wanted = content?.frameSize
    ask = wanted == asked ? nil : wanted
    crop = content.flatMap { CaptureGeometry.crop(content: $0.rectInFrame, in: buffer) }
  }
}
