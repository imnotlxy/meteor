#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import AVFoundation
import ImageIO

/// Reads a video's displayed size, length and a JPEG still frame for sending,
/// for the `cc.lxy.meteor/video_metadata` channel. Runs off the main thread
/// because decoding the still frame can take a while.
enum VideoMetadataReader {
  private static let maximumThumbnailEdge: CGFloat = 800

  static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "readVideo" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard
      let arguments = call.arguments as? [String: Any],
      let path = arguments["path"] as? String,
      let thumbnailPath = arguments["thumbnailPath"] as? String
    else {
      result(FlutterError(
        code: "invalid_video",
        message: "Expected a video path and a thumbnail path",
        details: nil
      ))
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let metadata = read(path: path, thumbnailPath: thumbnailPath)
      DispatchQueue.main.async {
        result(metadata)
      }
    }
  }

  private static func read(path: String, thumbnailPath: String) -> [String: Any]? {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first else {
      return nil
    }
    let displayed = track.naturalSize.applying(track.preferredTransform)
    let width = Int(abs(displayed.width).rounded())
    let height = Int(abs(displayed.height).rounded())
    guard width > 0, height > 0 else {
      return nil
    }
    let seconds = CMTimeGetSeconds(asset.duration)
    let durationMs = seconds.isFinite ? Int((seconds * 1000).rounded()) : 0
    var metadata: [String: Any] = [
      "width": width,
      "height": height,
      "durationMs": durationMs,
    ]

    let generator = AVAssetImageGenerator(asset: asset)
    generator.appliesPreferredTrackTransform = true
    generator.maximumSize = CGSize(width: maximumThumbnailEdge, height: maximumThumbnailEdge)
    let stillTime = CMTime(seconds: seconds > 1 ? 1 : 0, preferredTimescale: 600)
    if
      let frame = try? generator.copyCGImage(at: stillTime, actualTime: nil),
      writeJpeg(frame, to: URL(fileURLWithPath: thumbnailPath))
    {
      metadata["thumbnailWidth"] = frame.width
      metadata["thumbnailHeight"] = frame.height
    }
    return metadata
  }

  private static func writeJpeg(_ image: CGImage, to url: URL) -> Bool {
    guard let destination = CGImageDestinationCreateWithURL(
      url as CFURL,
      "public.jpeg" as CFString,
      1,
      nil
    ) else {
      return false
    }
    let options = [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary
    CGImageDestinationAddImage(destination, image, options)
    return CGImageDestinationFinalize(destination)
  }
}
