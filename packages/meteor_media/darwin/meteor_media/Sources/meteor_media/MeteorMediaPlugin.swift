#if os(iOS)
import Flutter
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation

/// Registers `meteor/video_metadata` on iOS and macOS, and `meteor/camera`
/// and `meteor/image_saver` on iOS.
public final class MeteorMediaPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #elseif os(macOS)
    let messenger = registrar.messenger
    #endif
    FlutterMethodChannel(
      name: "meteor/video_metadata",
      binaryMessenger: messenger
    ).setMethodCallHandler(VideoMetadataReader.handle)
    #if os(iOS)
    FlutterMethodChannel(
      name: "meteor/camera",
      binaryMessenger: messenger
    ).setMethodCallHandler(CameraCapture(presenter: PresentingViewController.top).handle)
    FlutterMethodChannel(
      name: "meteor/image_saver",
      binaryMessenger: messenger
    ).setMethodCallHandler(ImageSaver.handle)
    #endif
  }
}
