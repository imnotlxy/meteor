#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation
#if os(iOS)
import meteor_plugin_support
#endif

/// Registers `cc.lxy.meteor/video_metadata` and `cc.lxy.meteor/qr_camera` on
/// iOS and macOS, and `cc.lxy.meteor/camera` and `cc.lxy.meteor/image_saver`
/// on iOS.
public final class MeteorMediaPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #elseif os(macOS)
    let messenger = registrar.messenger
    #endif
    FlutterMethodChannel(
      name: "cc.lxy.meteor/video_metadata",
      binaryMessenger: messenger
    ).setMethodCallHandler(VideoMetadataReader.handle)
    #if os(iOS)
    let textures = registrar.textures()
    #elseif os(macOS)
    let textures = registrar.textures
    #endif
    QrCameraChannel.register(messenger: messenger, textures: textures) {
      [weak registrar] in
      #if os(iOS)
      return (registrar?.viewController ?? PresentingViewController.top())?.view.layer
      #elseif os(macOS)
      return registrar?.view?.layer
      #endif
    }
    #if os(iOS)
    FlutterMethodChannel(
      name: "cc.lxy.meteor/camera",
      binaryMessenger: messenger
    ).setMethodCallHandler(CameraCapture(presenter: PresentingViewController.top).handle)
    FlutterMethodChannel(
      name: "cc.lxy.meteor/image_saver",
      binaryMessenger: messenger
    ).setMethodCallHandler(ImageSaver.handle)
    #endif
  }
}
