import Flutter
import UIKit
import meteor_plugin_support

/// Saves a downloaded file where the user picks, through the system's
/// document picker, for the `cc.lxy.meteor/file_exporter` channel. Images
/// are copied through `ImageClipboard` and attachments pasted through
/// `AttachmentClipboard`; sign-in pages open through `BrowserSignIn`.
public final class MeteorFilesPlugin: NSObject, FlutterPlugin, UIDocumentPickerDelegate {
  private var pendingFileExportResult: FlutterResult?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/file_exporter",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(MeteorFilesPlugin(), channel: channel)
    ImageClipboard.register(with: registrar)
    AttachmentClipboard.register(with: registrar)
    BrowserSignIn.register(with: registrar)
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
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
      exportFile(sourcePath: sourcePath, result: result)
    default:
      result(FlutterMethodNotImplemented)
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

    guard let presenter = PresentingViewController.top() else {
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

  public func documentPicker(
    _ controller: UIDocumentPickerViewController,
    didPickDocumentsAt urls: [URL]
  ) {
    let result = pendingFileExportResult
    pendingFileExportResult = nil
    result?(!urls.isEmpty)
  }

  public func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    let result = pendingFileExportResult
    pendingFileExportResult = nil
    result?(false)
  }
}
