// What the share extension reads of pictures and videos before they are
// sent, and the copies it makes of a picture: the one that is sent, without
// what the camera noted in it, and small ones for the message and the sheet.
// Nothing after this looks at a picture's pixels again.
//
// An extension is ended once it holds more than about 120 MB on iOS, so a
// picture is only ever read in a way whose memory was measured and stays far
// below that, and goes as a file when there is none.
import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What becomes of a shared picture.
enum PicturePlan: Equatable {
  /// A copy with this long side is sent in its place.
  case rewritten(longSide: Int)
  /// The file is sent as a picture the way it came.
  case asItIs
  /// Reading it would take more memory than there is, so it is sent as a
  /// file, which nothing has to read.
  case file
}

enum ShareMedia {
  /// The largest long side a picture is sent with, as in the app.
  static let maxLongSide = 2560
  private static let jpegQuality = 0.9
  private static let maximumThumbnailEdge = 800
  /// The sheet shows a picture this small, and gets a copy of that size so
  /// that Flutter does not decode more for it.
  private static let previewLongSide = 256
  /// What a chat shows in place.
  private static let sendableImageTypes: Set<UTType> = [.jpeg, .png, .gif, .webP]
  /// What reading a picture whole may take. ImageIO holds up to ten bytes
  /// for each pixel of a GIF or WebP while it makes a small copy of one.
  static let wholePictureBudget = 32 * 1024 * 1024
  private static let bytesPerWholePixel = 10
  /// HEIF is read a tile at a time, in 30 MB for the 48 megapixels of a
  /// phone's largest photos. Nothing larger was measured.
  private static let largestTiledPixels = 50_000_000

  /// Fills in what the files of [draft] are, replacing pictures by their
  /// copies. Takes a while, so not for the main thread.
  static func describe(_ draft: ShareDraft) async {
    for index in draft.files.indices {
      let file = draft.files[index]
      let url = URL(fileURLWithPath: file.path)
      let type = file.mimeType.flatMap { UTType(mimeType: $0) }
        ?? UTType(filenameExtension: url.pathExtension)
      if type?.conforms(to: .image) == true {
        // What ImageIO used for one picture is gone before the next.
        autoreleasepool {
          draft.files[index] = picture(file, folder: draft.newFolder())
        }
      } else if type?.conforms(to: .audiovisualContent) == true {
        draft.files[index] = await video(file, folder: draft.newFolder())
      }
    }
  }

  /// How a picture of [type] with [frames] frames is sent, going by what
  /// ImageIO was measured to hold for each kind:
  ///
  /// - A JPEG is scaled while it is decoded when its sides are halved, in
  ///   3 MB whatever its size. Any other size takes 35 to 57 MB.
  /// - HEIF takes 30 MB at most.
  /// - A small copy of a PNG takes 20 MB, a scaled one of a phone's
  ///   screenshot 47 MB, so a PNG is sent as it is.
  /// - GIF and WebP are read whole.
  static func plan(type: UTType, width: Int, height: Int, frames: Int) -> PicturePlan {
    guard width > 0, height > 0 else {
      return .file
    }
    let longSide = max(width, height)
    let pixels = width.multipliedReportingOverflow(by: height)
    let whole = pixels.partialValue.multipliedReportingOverflow(by: bytesPerWholePixel)
    let fitsWhole =
      !pixels.overflow && !whole.overflow && whole.partialValue <= wholePictureBudget
    if frames > 1 {
      return sendableImageTypes.contains(type) && fitsWhole ? .asItIs : .file
    }
    switch type {
    case .jpeg:
      let halved = (0...3).map { longSide >> $0 }.first { $0 <= maxLongSide }
      return halved.map { .rewritten(longSide: $0) } ?? .file
    case .heic, .heif:
      return !pixels.overflow && pixels.partialValue <= largestTiledPixels
        ? .rewritten(longSide: min(longSide, maxLongSide)) : .file
    case .png:
      return longSide <= 2 * maxLongSide ? .asItIs : .file
    case .gif, .webP:
      return fitsWhole ? .asItIs : .file
    default:
      return .file
    }
  }

  static func picture(_ file: StagedFile, folder: URL) -> StagedFile {
    let url = URL(fileURLWithPath: file.path)
    guard
      let source = CGImageSourceCreateWithURL(url as CFURL, unread),
      let type = (CGImageSourceGetType(source) as String?).flatMap({ UTType($0) }),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, unread) as? [CFString: Any],
      let storedWidth = properties[kCGImagePropertyPixelWidth] as? Int,
      let storedHeight = properties[kCGImagePropertyPixelHeight] as? Int
    else {
      return file
    }
    let frames = CGImageSourceGetCount(source)
    let plan = plan(type: type, width: storedWidth, height: storedHeight, frames: frames)
    guard
      plan != .file,
      (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false))
        != nil
    else {
      return file
    }
    var sent = file
    if case .rewritten(let longSide) = plan {
      let hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool == true
      guard
        let copy = rewritten(
          file, from: source, as: hasAlpha ? .png : .jpeg, longSide: longSide, folder: folder)
      else {
        return file
      }
      sent = copy
    }
    // Without a small copy the message would have nothing to show before
    // the picture is fetched, and the picture goes as a file.
    guard
      let thumbnail = smallCopy(
        of: URL(fileURLWithPath: sent.path), longSide: maximumThumbnailEdge,
        to: folder.appendingPathComponent("thumbnail"))
    else {
      return sent.path == file.path ? file : unmeasured(sent)
    }
    guard let shown = shownSize(of: URL(fileURLWithPath: sent.path)) else {
      return unmeasured(sent)
    }
    sent.width = shown.width
    sent.height = shown.height
    sent.isAnimated = frames > 1
    sent.thumbnail = thumbnail
    if let preview = smallCopy(
      of: URL(fileURLWithPath: thumbnail.path), longSide: previewLongSide,
      to: folder.appendingPathComponent("preview"))
    {
      sent.previewPath = preview.path
    }
    return sent
  }

  private static let unread = [kCGImageSourceShouldCache: false] as CFDictionary

  /// The pixels of the picture at [url] the way up it is shown.
  private static func shownSize(of url: URL) -> (width: Int, height: Int)? {
    guard
      let source = CGImageSourceCreateWithURL(url as CFURL, unread),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, unread) as? [CFString: Any],
      let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else {
      return nil
    }
    let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
    let isTurnedByAQuarter = (5...8).contains(orientation)
    return isTurnedByAQuarter ? (height, width) : (width, height)
  }

  private static func unmeasured(_ file: StagedFile) -> StagedFile {
    var file = file
    file.width = nil
    file.height = nil
    return file
  }

  /// [file] as a copy of [longSide] without what the camera noted in it,
  /// which replaces it. ImageIO scales it on the way from one file to the
  /// other.
  private static func rewritten(
    _ file: StagedFile, from source: CGImageSource, as target: UTType, longSide: Int, folder: URL
  ) -> StagedFile? {
    let name = named(file.name, as: target)
    let copy = folder.appendingPathComponent(name)
    guard
      let destination = CGImageDestinationCreateWithURL(
        copy as CFURL, target.identifier as CFString, 1, nil)
    else {
      return nil
    }
    let absent = kCFNull as Any
    let options =
      [
        kCGImageDestinationLossyCompressionQuality: jpegQuality,
        kCGImageDestinationImageMaxPixelSize: longSide,
        kCGImageMetadataShouldExcludeGPS: true,
        kCGImageMetadataShouldExcludeXMP: true,
        kCGImagePropertyGPSDictionary: absent,
        kCGImagePropertyExifDictionary: absent,
        kCGImagePropertyExifAuxDictionary: absent,
        kCGImagePropertyIPTCDictionary: absent,
        kCGImagePropertyMakerAppleDictionary: absent,
      ] as CFDictionary
    CGImageDestinationAddImageFromSource(destination, source, 0, options)
    guard CGImageDestinationFinalize(destination) else {
      try? FileManager.default.removeItem(at: copy)
      return nil
    }
    try? FileManager.default.removeItem(
      at: URL(fileURLWithPath: file.path).deletingLastPathComponent())
    return StagedFile(
      path: copy.path,
      name: name,
      mimeType: target.preferredMIMEType,
      size: ShareDraft.size(of: copy)
    )
  }

  /// The picture at [url] no larger than [longSide] and the way up it is
  /// shown, as a JPEG, or a PNG if it is see-through.
  private static func smallCopy(of url: URL, longSide: Int, to target: URL) -> StagedThumbnail? {
    let options =
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: longSide,
        kCGImageSourceShouldCache: false,
      ] as CFDictionary
    guard
      let source = CGImageSourceCreateWithURL(url as CFURL, unread),
      let small = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
    else {
      return nil
    }
    let opaque: Set<CGImageAlphaInfo> = [.none, .noneSkipFirst, .noneSkipLast]
    let type: UTType = opaque.contains(small.alphaInfo) ? .jpeg : .png
    guard write(small, as: type, to: target, quality: 0.8) else {
      return nil
    }
    return StagedThumbnail(
      path: target.path, mimeType: type.preferredMIMEType ?? "image/jpeg", width: small.width,
      height: small.height)
  }

  static func video(_ file: StagedFile, folder: URL) async -> StagedFile {
    let asset = AVURLAsset(url: URL(fileURLWithPath: file.path))
    guard
      let track = try? await asset.loadTracks(withMediaType: .video).first,
      case let (naturalSize, preferredTransform)? = try? await track.load(
        .naturalSize, .preferredTransform)
    else {
      return file
    }
    let displayed = naturalSize.applying(preferredTransform)
    let width = Int(abs(displayed.width).rounded())
    let height = Int(abs(displayed.height).rounded())
    guard width > 0, height > 0 else {
      return file
    }
    var file = file
    file.width = width
    file.height = height
    let seconds = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? .nan
    if seconds.isFinite {
      file.durationMillis = Int((seconds * 1000).rounded())
    }
    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    let edge = CGFloat(maximumThumbnailEdge)
    generator.maximumSize = CGSize(width: edge, height: edge)
    let stillTime = CMTime(seconds: seconds > 1 ? 1 : 0, preferredTimescale: 600)
    let still = folder.appendingPathComponent("thumbnail.jpg")
    if let frame = try? await generator.image(at: stillTime).image,
      (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false))
        != nil,
      write(frame, as: .jpeg, to: still, quality: 0.8)
    {
      file.thumbnail = StagedThumbnail(
        path: still.path, mimeType: "image/jpeg", width: frame.width, height: frame.height)
    }
    return file
  }

  /// [name] with an extension [type] goes by.
  private static func named(_ name: String, as type: UTType) -> String {
    let given = (name as NSString).pathExtension
    if UTType(filenameExtension: given) == type {
      return name
    }
    let stem = (name as NSString).deletingPathExtension
    return "\(stem.isEmpty ? "shared" : stem).\(type.preferredFilenameExtension ?? "jpg")"
  }

  private static func write(_ image: CGImage, as type: UTType, to url: URL, quality: Double) -> Bool {
    guard
      let destination = CGImageDestinationCreateWithURL(
        url as CFURL, type.identifier as CFString, 1, nil)
    else {
      return false
    }
    let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
    CGImageDestinationAddImage(destination, image, options)
    return CGImageDestinationFinalize(destination)
  }
}
