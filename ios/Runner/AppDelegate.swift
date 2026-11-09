import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var systemLinks: SystemLinks?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorSystemLinks") {
      let systemLinks = SystemLinks(messenger: registrar.messenger())
      registrar.addSceneDelegate(systemLinks)
      self.systemLinks = systemLinks
    }
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorDarwinPlatform") else {
      return
    }
    let darwinPlatformChannel = FlutterMethodChannel(
      name: "cc.lxy.meteor/darwin_platform",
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

/// Passes the `matrix:` links Meteor is opened with to Dart on the
/// `cc.lxy.meteor/system_links` channel. Until Dart listens, only the latest
/// link is kept.
final class SystemLinks: NSObject, FlutterSceneLifeCycleDelegate {
  private let channel: FlutterMethodChannel
  private var isDartListening = false
  private var pendingLink: String?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/system_links",
      binaryMessenger: messenger
    )
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, call.method == "listen" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.isDartListening = true
      result(self.pendingLink)
      self.pendingLink = nil
    }
  }

  /// A link that launches the app arrives here rather than in
  /// `scene(_:openURLContexts:)`. The connection itself is left to others.
  func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions?
  ) -> Bool {
    receive(connectionOptions?.urlContexts ?? [])
    return false
  }

  func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) -> Bool {
    return receive(URLContexts)
  }

  @discardableResult
  private func receive(_ contexts: Set<UIOpenURLContext>) -> Bool {
    guard
      let link = contexts.map(\.url).first(where: { $0.scheme?.lowercased() == "matrix" })
    else {
      return false
    }
    if isDartListening {
      channel.invokeMethod("open", arguments: link.absoluteString)
    } else {
      pendingLink = link.absoluteString
    }
    return true
  }
}
