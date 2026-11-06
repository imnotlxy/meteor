import Cocoa
import FlutterMacOS
import UserNotifications

class MainFlutterWindow: NSWindow {
  private var systemLinks: SystemLinks?
  private var trackpad: Trackpad?

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    RegisterGeneratedPlugins(registry: flutterViewController)
    configureDarwinPlatformChannel(flutterViewController: flutterViewController)
    let systemLinksRegistrar = flutterViewController.registrar(forPlugin: "MeteorSystemLinks")
    let systemLinks = SystemLinks(messenger: systemLinksRegistrar.messenger)
    systemLinksRegistrar.addApplicationDelegate(systemLinks)
    self.systemLinks = systemLinks
    self.trackpad = Trackpad(messenger: flutterViewController.engine.binaryMessenger)
    #if METEOR_PERF
      configurePerfWindowChannel(flutterViewController: flutterViewController)
    #endif

    super.awakeFromNib()
  }

  #if METEOR_PERF
    /// Lets tool/perf size the window. Only `tool/perf/run.sh macos` defines
    /// METEOR_PERF, so no other build contains this channel.
    private func configurePerfWindowChannel(
      flutterViewController: FlutterViewController
    ) {
      let channel = FlutterMethodChannel(
        name: "meteor/perf_window",
        binaryMessenger: flutterViewController.engine.binaryMessenger
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard
          let self,
          call.method == "setContentSize",
          let arguments = call.arguments as? [String: Any],
          let width = arguments["width"] as? Int,
          let height = arguments["height"] as? Int
        else {
          result(FlutterMethodNotImplemented)
          return
        }
        // Keeps the top-left corner in place, like dragging the bottom-right
        // corner of the window.
        let content = self.contentRect(forFrameRect: self.frame)
        let target = NSRect(
          x: content.minX,
          y: content.maxY - CGFloat(height),
          width: CGFloat(width),
          height: CGFloat(height)
        )
        self.setFrame(self.frameRect(forContentRect: target), display: true)
        result(nil)
      }
    }
  #endif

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

/// Passes the `matrix:` links Meteor is opened with to Dart on the
/// `cc.lxy.meteor/system_links` channel. Until Dart listens, only the latest
/// link is kept.
final class SystemLinks: NSObject, FlutterAppLifecycleDelegate {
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

  func handleOpen(_ urls: [URL]) -> Bool {
    guard let link = urls.last(where: { $0.scheme?.lowercased() == "matrix" }) else {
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

/// Plays the trackpad's haptics, which `HapticFeedback` does not reach on macOS.
final class Trackpad {
  private let channel: FlutterMethodChannel

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "cc.lxy.meteor/trackpad", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "playAlignmentHaptic":
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
