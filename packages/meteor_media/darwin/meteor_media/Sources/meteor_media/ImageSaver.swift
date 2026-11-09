#if os(iOS)
import Flutter
import Photos

/// Adds edited images to the Photos library, for the
/// `cc.lxy.meteor/image_saver` channel.
enum ImageSaver {
  static func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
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
      savePngToGallery(typedData.data, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private static func savePngToGallery(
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
#endif
