import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    configureDarwinPlatformChannel(flutterViewController: flutterViewController)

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
}
