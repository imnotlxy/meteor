#if os(iOS)
import AVFoundation
import Flutter
import UIKit
import UniformTypeIdentifiers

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

/// Finds what the camera is presented over. A plugin has no hold on the app
/// delegate's window, so the key window is looked up the way the app
/// delegate did: its own window first, then the connected scenes'.
enum PresentingViewController {
  static func top() -> UIViewController? {
    topViewController(from: activeWindow()?.rootViewController)
  }

  private static func activeWindow() -> UIWindow? {
    let appWindow = UIApplication.shared.delegate?.window ?? nil
    if let appWindow, appWindow.isKeyWindow {
      return appWindow
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else {
        continue
      }
      if let keyWindow = windowScene.windows.first(where: { $0.isKeyWindow }) {
        return keyWindow
      }
    }
    return appWindow
  }

  private static func topViewController(from root: UIViewController?) -> UIViewController? {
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
}
#endif
