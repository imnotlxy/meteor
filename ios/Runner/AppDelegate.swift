import AVFoundation
import Flutter
import ImageIO
import Photos
import Speech
import UIKit
import UniformTypeIdentifiers
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate, UIDocumentPickerDelegate {
  private var pendingFileExportResult: FlutterResult?
  private var cameraCapture: CameraCapture?
  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorImageSaver") else {
      return
    }
    let channel = FlutterMethodChannel(
      name: "meteor/image_saver",
      binaryMessenger: registrar.messenger()
    )
    let transcriptionChannel = FlutterMethodChannel(
      name: "meteor/audio_transcription",
      binaryMessenger: registrar.messenger()
    )
    let fileExporterChannel = FlutterMethodChannel(
      name: "meteor/file_exporter",
      binaryMessenger: registrar.messenger()
    )
    let darwinPlatformChannel = FlutterMethodChannel(
      name: "meteor/darwin_platform",
      binaryMessenger: registrar.messenger()
    )
    FlutterMethodChannel(
      name: "meteor/video_metadata",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler(VideoMetadataReader.handle)
    let cameraCapture = CameraCapture { [weak self] in
      self?.topViewController(from: self?.activeWindow()?.rootViewController)
    }
    self.cameraCapture = cameraCapture
    FlutterMethodChannel(
      name: "meteor/camera",
      binaryMessenger: registrar.messenger()
    ).setMethodCallHandler(cameraCapture.handle)

    darwinPlatformChannel.setMethodCallHandler { call, result in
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
        if #available(iOS 16.0, *) {
          UNUserNotificationCenter.current().setBadgeCount(count) { _ in
            result(nil)
          }
        } else {
          UIApplication.shared.applicationIconBadgeNumber = count
          result(nil)
        }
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

    fileExporterChannel.setMethodCallHandler { call, result in
      switch call.method {
      case "exportFile":
        guard
          let arguments = call.arguments as? [String: Any],
          let sourcePath = arguments["sourcePath"] as? String
        else {
          result(FlutterError(
            code: "invalid_file",
            message: "Expected a source path",
            details: nil
          ))
          return
        }
        self.exportFile(sourcePath: sourcePath, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    transcriptionChannel.setMethodCallHandler { call, result in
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

    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "savePngToGallery":
        guard let typedData = call.arguments as? FlutterStandardTypedData else {
          result(FlutterError(
            code: "invalid_image",
            message: "Expected PNG bytes",
            details: nil
          ))
          return
        }
        self.savePngToGallery(typedData.data, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Remote pushes are grouped by the notification service extension via
  /// `threadIdentifier`; the raw gateway payload carries `room_id` as a
  /// fallback when the extension did not run.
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

  private func exportFile(sourcePath: String, result: @escaping FlutterResult) {
    guard pendingFileExportResult == nil else {
      result(FlutterError(
        code: "export_in_progress",
        message: "Another file is already being saved",
        details: nil
      ))
      return
    }

    let sourceURL = URL(fileURLWithPath: sourcePath)
    guard FileManager.default.fileExists(atPath: sourceURL.path) else {
      result(FlutterError(
        code: "missing_file",
        message: "The downloaded file is unavailable",
        details: nil
      ))
      return
    }

    let picker = UIDocumentPickerViewController(forExporting: [sourceURL], asCopy: true)
    picker.delegate = self
    pendingFileExportResult = result

    guard let presenter = topViewController(from: activeWindow()?.rootViewController) else {
      pendingFileExportResult = nil
      result(FlutterError(
        code: "export_failed",
        message: "Could not open the save dialog",
        details: nil
      ))
      return
    }
    presenter.present(picker, animated: true)
  }

  private func activeWindow() -> UIWindow? {
    if let window, window.isKeyWindow {
      return window
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else {
        continue
      }
      if let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) {
        return keyWindow
      }
    }
    return window
  }

  private func topViewController(from root: UIViewController?) -> UIViewController? {
    if let presented = root?.presentedViewController {
      return topViewController(from: presented)
    }
    if let navigation = root as? UINavigationController {
      return topViewController(from: navigation.visibleViewController)
    }
    if let tabs = root as? UITabBarController {
      return topViewController(from: tabs.selectedViewController)
    }
    return root
  }

  func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    let result = pendingFileExportResult
    pendingFileExportResult = nil
    result?(!urls.isEmpty)
  }

  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingFileExportResult
    pendingFileExportResult = nil
    result?(false)
  }

  private func transcribeAudio(
    _ data: Data,
    mimeType: String?,
    localeIdentifier: String?,
    result: @escaping FlutterResult
  ) {
    guard #available(iOS 10.0, *) else {
      result(FlutterError(
        code: "unsupported_platform",
        message: "Speech recognition requires iOS 10 or later",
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

  private func savePngToGallery(
    _ data: Data,
    result: @escaping FlutterResult
  ) {
    let requestSave = {
      PHPhotoLibrary.shared().performChanges {
        let request = PHAssetCreationRequest.forAsset()
        request.addResource(with: .photo, data: data, options: nil)
      } completionHandler: { success, error in
        DispatchQueue.main.async {
          if success {
            result(true)
          } else {
            result(FlutterError(
              code: "save_failed",
              message: error?.localizedDescription ?? "Could not save image",
              details: nil
            ))
          }
        }
      }
    }

    if #available(iOS 14, *) {
      PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
        switch status {
        case .authorized, .limited:
          requestSave()
        default:
          DispatchQueue.main.async {
            result(FlutterError(
              code: "permission_denied",
              message: "Photo library permission was denied",
              details: nil
            ))
          }
        }
      }
    } else {
      PHPhotoLibrary.requestAuthorization { status in
        if status == .authorized {
          requestSave()
        } else {
          DispatchQueue.main.async {
            result(FlutterError(
              code: "permission_denied",
              message: "Photo library permission was denied",
              details: nil
            ))
          }
        }
      }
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

/// Opens the system camera for the `meteor/camera` channel with photo and
/// video both allowed, so the user switches between them in the camera
/// itself; image_picker only ever asks for one of the two.
final class CameraCapture: NSObject, UIImagePickerControllerDelegate,
  UINavigationControllerDelegate
{
  private let presenter: () -> UIViewController?
  private var pendingResult: FlutterResult?

  init(presenter: @escaping () -> UIViewController?) {
    self.presenter = presenter
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "captureMedia" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard pendingResult == nil else {
      result(FlutterError(
        code: "capture_in_progress",
        message: "The camera is already open",
        details: nil
      ))
      return
    }
    // The same code image_picker reports, which the app reads as having no
    // camera to offer.
    guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
      result(FlutterError(
        code: "no_available_camera",
        message: "This device has no camera",
        details: nil
      ))
      return
    }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      present(result: result)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async {
          if granted {
            self.present(result: result)
          } else {
            result(Self.accessDenied)
          }
        }
      }
    default:
      result(Self.accessDenied)
    }
  }

  private static var accessDenied: FlutterError {
    FlutterError(
      code: "camera_access_denied",
      message: "Camera access is not allowed",
      details: nil
    )
  }

  private func present(result: @escaping FlutterResult) {
    guard let presenter = presenter() else {
      result(FlutterError(
        code: "camera_unavailable",
        message: "Could not open the camera",
        details: nil
      ))
      return
    }
    let available = UIImagePickerController.availableMediaTypes(for: .camera) ?? []
    let picker = UIImagePickerController()
    picker.sourceType = .camera
    picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
      .filter(available.contains)
    picker.videoQuality = .typeHigh
    picker.delegate = self
    pendingResult = result
    presenter.present(picker, animated: true)
  }

  func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
    picker.dismiss(animated: true)
    finish(nil)
  }

  func imagePickerController(
    _ picker: UIImagePickerController,
    didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]
  ) {
    // The recorded video is deleted along with the picker, so it is moved
    // out before the picker goes; moving within the temporary directory is
    // instant.
    if let recording = info[.mediaURL] as? URL {
      picker.dismiss(animated: true)
      finish(Self.keepVideo(recording))
      return
    }
    let photo = info[.originalImage] as? UIImage
    picker.dismiss(animated: true)
    guard let photo else {
      finish(Self.captureFailed)
      return
    }
    DispatchQueue.global(qos: .userInitiated).async {
      let captured = Self.writePhoto(photo)
      DispatchQueue.main.async {
        self.finish(captured)
      }
    }
  }

  private func finish(_ value: Any?) {
    let result = pendingResult
    pendingResult = nil
    result?(value)
  }

  private static var captureFailed: FlutterError {
    FlutterError(
      code: "capture_failed",
      message: "The camera did not hand over what it captured",
      details: nil
    )
  }

  private static func temporaryURL(pathExtension: String) -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("camera-\(UUID().uuidString)")
      .appendingPathExtension(pathExtension)
  }

  private static func keepVideo(_ recording: URL) -> Any {
    let pathExtension = recording.pathExtension.isEmpty ? "mov" : recording.pathExtension
    let destination = temporaryURL(pathExtension: pathExtension)
    do {
      try FileManager.default.moveItem(at: recording, to: destination)
    } catch {
      return captureFailed
    }
    return [
      "path": destination.path,
      "mimeType": UTType(filenameExtension: pathExtension)?.preferredMIMEType
        ?? "video/quicktime",
    ]
  }

  /// Drawn upright first, because the camera hands over sensor-oriented
  /// pixels with only a rotation flag, which not every reader of the sent
  /// photo honours.
  private static func writePhoto(_ photo: UIImage) -> Any {
    let size = CGSize(
      width: photo.size.width * photo.scale,
      height: photo.size.height * photo.scale
    )
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      photo.draw(in: CGRect(origin: .zero, size: size))
    }
    let destination = temporaryURL(pathExtension: "jpg")
    guard
      let data = upright.jpegData(compressionQuality: 1),
      (try? data.write(to: destination)) != nil
    else {
      return captureFailed
    }
    return ["path": destination.path, "mimeType": "image/jpeg"]
  }
}
