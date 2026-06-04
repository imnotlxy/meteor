import Flutter
import Photos
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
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
