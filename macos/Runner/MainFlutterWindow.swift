import AVFoundation
import Cocoa
import FlutterMacOS
import ImageIO
import Speech
import UserNotifications

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    configureAudioTranscriptionChannel(flutterViewController: flutterViewController)
    configureDarwinPlatformChannel(flutterViewController: flutterViewController)
    FlutterMethodChannel(
      name: "meteor/video_metadata",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    ).setMethodCallHandler(VideoMetadataReader.handle)

    super.awakeFromNib()
  }

  private func configureDarwinPlatformChannel(
    flutterViewController: FlutterViewController
  ) {
    let channel = FlutterMethodChannel(
      name: "meteor/darwin_platform",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "appGroupContainerPath":
        guard
          let arguments = call.arguments as? [String: Any],
          let identifier = arguments["appGroupIdentifier"] as? String
        else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected an app group identifier",
            details: nil
          ))
          return
        }
        result(
          FileManager.default
            .containerURL(forSecurityApplicationGroupIdentifier: identifier)?
            .path
        )
      case "setBadgeCount":
        let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        result(nil)
      case "removeDeliveredNotifications":
        guard let roomId = (call.arguments as? [String: Any])?["roomId"] as? String else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected a room id",
            details: nil
          ))
          return
        }
        Self.removeDeliveredNotifications(roomId: roomId, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Remote pushes are presented by the system, not by
  /// `flutter_local_notifications`, so they are matched by the room they
  /// carry rather than by a local notification id.
  private static func removeDeliveredNotifications(roomId: String, result: @escaping FlutterResult) {
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { notifications in
      let identifiers = notifications
        .filter { notification in
          let content = notification.request.content
          return content.threadIdentifier == roomId
            || content.userInfo["room_id"] as? String == roomId
        }
        .map { $0.request.identifier }
      if !identifiers.isEmpty {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
      }
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }

  private func configureAudioTranscriptionChannel(
    flutterViewController: FlutterViewController
  ) {
    let channel = FlutterMethodChannel(
      name: "meteor/audio_transcription",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "transcribeAudio":
        guard
          let arguments = call.arguments as? [String: Any],
          let typedData = arguments["audioBytes"] as? FlutterStandardTypedData
        else {
          result(FlutterError(
            code: "invalid_audio",
            message: "Expected audio bytes",
            details: nil
          ))
          return
        }
        let mimeType = arguments["mimeType"] as? String
        let localeIdentifier = arguments["localeIdentifier"] as? String
        self.transcribeAudio(
          typedData.data,
          mimeType: mimeType,
          localeIdentifier: localeIdentifier,
          result: result
        )
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func transcribeAudio(
    _ data: Data,
    mimeType: String?,
    localeIdentifier: String?,
    result: @escaping FlutterResult
  ) {
    guard #available(macOS 10.15, *) else {
      result(FlutterError(
        code: "unsupported_platform",
        message: "Speech recognition requires macOS 10.15 or later",
        details: nil
      ))
      return
    }

    SFSpeechRecognizer.requestAuthorization { status in
      guard status == .authorized else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "permission_denied",
            message: "Speech recognition permission was denied",
            details: nil
          ))
        }
        return
      }

      let recognitionLocale = Locale(identifier: localeIdentifier ?? "zh-CN")
      let recognizer = SFSpeechRecognizer(locale: recognitionLocale)
      guard let recognizer, recognizer.isAvailable else {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "speech_unavailable",
            message: "Speech recognition is not available right now",
            details: nil
          ))
        }
        return
      }

      let fileURL = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString)
        .appendingPathExtension(self.audioFileExtension(for: mimeType))

      do {
        try data.write(to: fileURL, options: .atomic)
      } catch {
        DispatchQueue.main.async {
          result(FlutterError(
            code: "write_failed",
            message: "Could not prepare audio for transcription",
            details: error.localizedDescription
          ))
        }
        return
      }

      let request = SFSpeechURLRecognitionRequest(url: fileURL)
      request.shouldReportPartialResults = false
      var hasReturned = false
      var recognitionTask: SFSpeechRecognitionTask?
      recognitionTask = recognizer.recognitionTask(with: request) { transcriptionResult, error in
        if hasReturned {
          return
        }

        if let transcriptionResult, transcriptionResult.isFinal {
          hasReturned = true
          recognitionTask?.cancel()
          try? FileManager.default.removeItem(at: fileURL)
          DispatchQueue.main.async {
            result(transcriptionResult.bestTranscription.formattedString)
          }
          return
        }

        if let error {
          hasReturned = true
          recognitionTask?.cancel()
          try? FileManager.default.removeItem(at: fileURL)
          DispatchQueue.main.async {
            result(FlutterError(
              code: "transcription_failed",
              message: error.localizedDescription,
              details: nil
            ))
          }
        }
      }
    }
  }

  private func audioFileExtension(for mimeType: String?) -> String {
    switch mimeType?.lowercased() {
    case "audio/mp4", "audio/x-m4a", "audio/aac":
      return "m4a"
    case "audio/wav", "audio/x-wav":
      return "wav"
    case "audio/aiff", "audio/x-aiff":
      return "aiff"
    case "audio/mpeg", "audio/mp3":
      return "mp3"
    case "audio/ogg", "audio/opus":
      return "ogg"
    default:
      return "m4a"
    }
  }
}

/// Reads a video's displayed size, length and a JPEG still frame for sending,
/// for the `meteor/video_metadata` channel. Runs off the main thread because
/// decoding the still frame can take a while.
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
