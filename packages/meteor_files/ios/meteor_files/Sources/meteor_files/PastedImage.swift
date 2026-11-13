import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns the formats a pasted image came in into the image to send.
enum PastedImage {
  enum Outcome: Equatable {
    case image(Data, mimeType: String)

    /// The name the Dart side knows the error by.
    case failure(String)

    /// No format gave any data, which is what reading another app's copy
    /// gives once the user declined to let Meteor paste it.
    case declined
  }

  /// The first of [types] whose data, which [read] gives (`nil` when there
  /// is none), yields a whole image; later ones are not read. An image none
  /// of its formats yield is reported, so the paste does not quietly turn
  /// into whatever text came with it.
  static func choose(_ types: [String], read: (String) -> Data?) -> Outcome {
    var error: String?
    for type in types {
      guard let data = read(type) else {
        continue
      }
      guard !data.isEmpty else {
        error = "unreadable"
        continue
      }
      guard decodes(data) else {
        error = "undecodable"
        continue
      }
      if let mimeType = ClipboardOffer.mimeType(of: type) {
        return .image(data, mimeType: mimeType)
      }
      guard let png = uprightPng(data) else {
        error = "unencodable"
        continue
      }
      return .image(png, mimeType: "image/png")
    }
    return error.map(Outcome.failure) ?? .declined
  }

  /// Decodes the first frame completely, so a truncated or corrupt image is
  /// caught here rather than after it was sent.
  static func decodes(_ data: Data) -> Bool {
    guard
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetCount(source) > 0,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else {
      return false
    }
    let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
    return CGImageSourceCreateImageAtIndex(source, 0, options) != nil
  }

  /// PNG keeps the pixels but not the metadata that told viewers how to
  /// turn them, such as the EXIF orientation of a photo, so the first frame
  /// is turned upright first, at full size.
  static func uprightPng(_ data: Data) -> Data? {
    guard
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else {
      return nil
    }
    let options = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: max(width, height),
      kCGImageSourceShouldCacheImmediately: true,
    ] as CFDictionary
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
      return nil
    }
    let png = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        png, UTType.png.identifier as CFString, 1, nil)
    else {
      return nil
    }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? png as Data : nil
  }
}
