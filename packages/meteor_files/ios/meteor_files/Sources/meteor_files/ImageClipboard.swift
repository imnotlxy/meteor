import Flutter
import UIKit

/// Copies images for the `cc.lxy.meteor/image_clipboard` channel, as one
/// pasteboard item holding the PNG every app can paste and the image as it
/// was sent, in its own format, for the apps that read that, e.g. so that a
/// GIF stays animated. The pasteboard keeps the data itself, so a decrypted
/// image is never written to a file.
final class ImageClipboard: NSObject, FlutterPlugin {
  /// One copy after the other, so that the last one asked for is the one
  /// left on the pasteboard.
  private let copies = DispatchQueue(label: "cc.lxy.meteor.files.image_clipboard")

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/image_clipboard",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(ImageClipboard(), channel: channel)
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    guard call.method == "write" else {
      result(FlutterMethodNotImplemented)
      return
    }
    let arguments = call.arguments as? [String: Any]
    guard let png = (arguments?["png"] as? FlutterStandardTypedData)?.data, !png.isEmpty else {
      result(FlutterError(code: "unavailable", message: "Expected a PNG", details: nil))
      return
    }
    let original = (arguments?["original"] as? FlutterStandardTypedData)?.data
    let originalMimeType = arguments?["originalMimeType"] as? String
    copies.async {
      guard PastedImage.decodes(png) else {
        DispatchQueue.main.async {
          result(FlutterError(code: "undecodable", message: "The PNG does not decode", details: nil))
        }
        return
      }
      let item = CopiedImage.pasteboardItem(
        png: png, original: original, originalMimeType: originalMimeType)
      DispatchQueue.main.async {
        UIPasteboard.general.setItems([item])
        result(nil)
      }
    }
  }
}
