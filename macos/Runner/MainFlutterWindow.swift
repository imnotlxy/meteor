import Cocoa
import FlutterMacOS
import Security
import UserNotifications

/// The container of an app group this app belongs to. macOS hands out a
/// container's path for any group, entitled or not, and an app without the
/// entitlement, such as a build signed for running locally, would find the
/// data of the Meteor signed with it there, or be refused by the system.
enum AppGroupContainer {
  static func path(of identifier: String) -> String? {
    guard
      let task = SecTaskCreateFromSelf(nil),
      let groups = SecTaskCopyValueForEntitlement(
        task, "com.apple.security.application-groups" as CFString, nil
      ) as? [String],
      groups.contains(identifier)
    else {
      return nil
    }
    return FileManager.default
      .containerURL(forSecurityApplicationGroupIdentifier: identifier)?
      .path
  }
}

class MainFlutterWindow: NSWindow {
  private var systemLinks: SystemLinks?
  private var trackpad: Trackpad?
  private var windowAttention: WindowAttentionChannel?
  private var callPanel: CallPanelChannel?

  override func awakeFromNib() {
    // Flutter and the Dart code are in the share extension, the only place
    // its sandbox lets it read them from, so that the app holds them once.
    let dartCode = Bundle.main.builtInPlugInsURL.flatMap {
      Bundle(
        url: $0.appendingPathComponent("ShareExtension.appex/Contents/Frameworks/App.framework"))
    }
    let flutterViewController = FlutterViewController(
      project: FlutterDartProject(precompiledDartBundle: dartCode))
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
    self.windowAttention = WindowAttentionChannel(
      window: self,
      messenger: flutterViewController.engine.binaryMessenger
    )
    self.callPanel = CallPanelChannel(
      window: self,
      messenger: flutterViewController.engine.binaryMessenger
    )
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
        name: "cc.lxy.meteor/perf_window",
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
    ForegroundPushPresenter.shared.install()
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/darwin_platform",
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
        result(AppGroupContainer.path(of: identifier))
      case "excludeFromBackup":
        guard let path = (call.arguments as? [String: Any])?["path"] as? String else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected a directory path",
            details: nil
          ))
          return
        }
        do {
          try BackupExclusion.exclude(directory: URL(fileURLWithPath: path, isDirectory: true))
          result(nil)
        } catch {
          result(FlutterError(
            code: "exclude_failed",
            message: error.localizedDescription,
            details: nil
          ))
        }
      case "setBadgeCount":
        let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
        NSApp.dockTile.badgeLabel = count > 0 ? String(count) : nil
        result(nil)
      case "setForegroundRule":
        let arguments = call.arguments as? [String: Any]
        let presenter = ForegroundPushPresenter.shared
        presenter.rule = ForegroundRule(
          notifies: arguments?["notifies"] as? Bool ?? true,
          openRoomId: arguments?["openRoomId"] as? String,
          accountId: arguments?["accountId"] as? String
        )
        presenter.install()
        result(nil)
      case "removeDeliveredNotifications":
        let arguments = call.arguments as? [String: Any]
        guard let roomId = arguments?["roomId"] as? String else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected a room id",
            details: nil
          ))
          return
        }
        Self.removeDeliveredNotifications(
          roomId: roomId,
          accountId: arguments?["accountId"] as? String,
          result: result
        )
      case "removeDeliveredEventNotifications":
        guard let eventId = (call.arguments as? [String: Any])?["eventId"] as? String else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected an event id",
            details: nil
          ))
          return
        }
        Self.removeDeliveredNotifications(eventId: eventId, result: result)
      case "setCallNotificationCategory":
        guard
          let arguments = call.arguments as? [String: Any],
          let answer = arguments["answer"] as? String,
          let decline = arguments["decline"] as? String
        else {
          result(FlutterError(
            code: "invalid_arguments",
            message: "Expected the labels of the call's buttons",
            details: nil
          ))
          return
        }
        Self.setCallNotificationCategory(answer: answer, decline: decline, result: result)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Remote pushes are presented by the system, not by
  /// `flutter_local_notifications`, so they are matched by the room they
  /// carry rather than by a local notification id.
  private static func removeDeliveredNotifications(
    roomId: String,
    accountId: String?,
    result: @escaping FlutterResult
  ) {
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { notifications in
      let identifiers = RoomPushes.identifiers(
        in: notifications.map {
          DeliveredPush(
            identifier: $0.request.identifier,
            threadIdentifier: $0.request.content.threadIdentifier,
            userInfo: $0.request.content.userInfo
          )
        },
        roomId: roomId,
        accountId: accountId
      )
      if !identifiers.isEmpty {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
      }
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }
}

extension MainFlutterWindow {
  /// The notification service extension shows a call's push as well when
  /// the app is not in front, which the app's own notification of the call
  /// stands in for.
  fileprivate static func removeDeliveredNotifications(
    eventId: String,
    result: @escaping FlutterResult
  ) {
    let center = UNUserNotificationCenter.current()
    center.getDeliveredNotifications { notifications in
      let identifiers = EventPushes.identifiers(
        in: notifications.map {
          DeliveredNotification(
            identifier: $0.request.identifier,
            userInfo: $0.request.content.userInfo
          )
        },
        eventId: eventId
      )
      if !identifiers.isEmpty {
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
      }
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }

  /// Set from Dart rather than with the plugin's other categories, as the
  /// labels follow the app's language, which may change while it runs.
  fileprivate static func setCallNotificationCategory(
    answer: String,
    decline: String,
    result: @escaping FlutterResult
  ) {
    let center = UNUserNotificationCenter.current()
    center.getNotificationCategories { categories in
      center.setNotificationCategories(
        CallNotificationCategory.replacing(
          in: categories,
          with: CallNotificationCategory.make(answer: answer, decline: decline)
        )
      )
      DispatchQueue.main.async {
        result(nil)
      }
    }
  }
}

/// The window's side of a call ringing on `cc.lxy.meteor/window_attention`,
/// as the Linux runner offers it: the Dock icon asks for attention, and the
/// window comes forward when the user answers from a notification.
final class WindowAttentionChannel {
  private let channel: FlutterMethodChannel
  private let attention = CallAttention(application: NSApp)
  private var activationObserver: NSObjectProtocol?

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "cc.lxy.meteor/window_attention", binaryMessenger: messenger)
    activationObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [attention] _ in
      attention.applicationDidBecomeActive()
    }
    channel.setMethodCallHandler { [attention, weak window] call, result in
      switch call.method {
      case "request":
        attention.request()
        result(nil)
      case "clear":
        attention.clear()
        result(nil)
      case "present":
        // Only for what the user did in a notification, never to ask for
        // attention: see `CallAttention`.
        NSApp.activate()
        if window?.isMiniaturized == true {
          window?.deminiaturize(nil)
        }
        window?.makeKeyAndOrderFront(nil)
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  deinit {
    if let activationObserver {
      NotificationCenter.default.removeObserver(activationObserver)
    }
  }
}

/// The panel of a ringing call on `cc.lxy.meteor/call_panel`, which Dart
/// shows and closes as the call rings and stops, and whose buttons it hears
/// of as of those of the call's notification.
final class CallPanelChannel {
  private let channel: FlutterMethodChannel
  private let controller = CallPanelController()

  init(window: NSWindow, messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "cc.lxy.meteor/call_panel", binaryMessenger: messenger)
    controller.onAnswer = { [channel] call in
      channel.invokeMethod("answer", arguments: call.arguments)
    }
    controller.onDecline = { [channel] call in
      channel.invokeMethod("decline", arguments: call.arguments)
    }
    channel.setMethodCallHandler { [controller, weak window] call, result in
      switch call.method {
      case "show":
        guard var arguments = call.arguments as? [String: Any] else {
          result(FlutterError(code: "invalid_arguments", message: "Expected the panel's content", details: nil))
          return
        }
        arguments["avatar"] = (arguments["avatar"] as? FlutterStandardTypedData)?.data
        guard let content = CallPanelContent(arguments: arguments) else {
          result(FlutterError(code: "invalid_arguments", message: "Expected the panel's content", details: nil))
          return
        }
        // The screen the user works on, which is the window's only while
        // the app is active.
        controller.show(content, on: NSApp.isActive ? window?.screen : nil)
        result(nil)
      case "close":
        controller.close()
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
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
