import Flutter
import UIKit
import UserNotifications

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
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorDarwinPlatform") else {
      return
    }
    let darwinPlatformChannel = FlutterMethodChannel(
      name: "meteor/darwin_platform",
      binaryMessenger: registrar.messenger()
    )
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
}
