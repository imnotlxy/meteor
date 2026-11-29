import AVFoundation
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
    RefreshesInAir.keepAppRunning()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorSystemLinks") {
      let systemLinks = SystemLinks(messenger: registrar.messenger())
      registrar.addSceneDelegate(systemLinks)
      self.systemLinks = systemLinks
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "MeteorCallAudioRoutes") {
      CallAudioRoutes.register(with: registrar)
    }
    ForegroundPushPresenter.shared.install()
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
        UNUserNotificationCenter.current().setBadgeCount(count) { _ in
          result(nil)
        }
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
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Remote pushes are grouped by the notification service extension via
  /// `threadIdentifier`; the raw gateway payload carries `room_id` as a
  /// fallback when the extension did not run.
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

/// Tells Dart on the `cc.lxy.meteor/call_audio` channel where a call may
/// play and where it does, as the audio session has it, and lets Dart choose
/// among them. Dart has LiveKit make the session one that plays and records
/// for the whole call; while it is anything else there is nothing to choose
/// from. While the call plays at the earpiece the screen goes off at the ear.
final class CallAudioRoutes: NSObject, FlutterPlugin {
  private static let speaker = "speaker"

  private let channel: FlutterMethodChannel
  private var routeChanges: NSObjectProtocol?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/call_audio",
      binaryMessenger: registrar.messenger()
    )
    registrar.addMethodCallDelegate(CallAudioRoutes(channel: channel), channel: channel)
  }

  private init(channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
  }

  deinit {
    stop()
  }

  /// The engine is gone with a call still told of, and no Dart is left to
  /// stop it.
  func detachFromEngine(for registrar: FlutterPluginRegistrar) {
    stop()
  }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any]
    switch call.method {
    case "start":
      start()
      result(nil)
    case "stop":
      stop()
      result(nil)
    case "aloud":
      answer(result) {
        try self.setAloud(
          arguments?["aloud"] as? Bool ?? false,
          evenWorn: arguments?["evenWorn"] as? Bool ?? false
        )
      }
    case "select":
      answer(result) { try self.select(arguments?["id"] as? String) }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private enum RouteError: Error {
    /// The route is no longer one of the session's.
    case gone
  }

  /// Dart tells a route that went away, after which the session tells its
  /// routes anew, from one the session refused.
  private func answer(_ result: FlutterResult, _ change: () throws -> Void) {
    do {
      try change()
      result(nil)
    } catch RouteError.gone {
      result(FlutterError(code: "route_gone", message: nil, details: nil))
    } catch {
      result(FlutterError(code: "session_failed", message: error.localizedDescription, details: nil))
    }
  }

  private func start() {
    if routeChanges == nil {
      // A change of the category or the mode comes as a change of the route.
      routeChanges = NotificationCenter.default.addObserver(
        forName: AVAudioSession.routeChangeNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in self?.tell() }
    }
    tell()
  }

  private func stop() {
    if let routeChanges {
      NotificationCenter.default.removeObserver(routeChanges)
    }
    routeChanges = nil
    UIDevice.current.isProximityMonitoringEnabled = false
  }

  /// A call that plays aloud leaves the speaker to a headset put on, as one
  /// seen does, unless the user chose the speaker over the headset they wear
  /// ([evenWorn]).
  private func setAloud(_ aloud: Bool, evenWorn: Bool) throws {
    let session = AVAudioSession.sharedInstance()
    try session.setMode(aloud ? .videoChat : .voiceChat)
    try session.overrideOutputAudioPort(aloud && evenWorn ? .speaker : .none)
  }

  /// Every way but the speaker goes with a microphone, which is what the
  /// session lets an app prefer.
  private func select(_ id: String?) throws {
    let session = AVAudioSession.sharedInstance()
    guard let input = session.availableInputs?.first(where: { $0.uid == id }) else {
      throw RouteError.gone
    }
    try session.setPreferredInput(input)
  }

  private func tell() {
    let session = AVAudioSession.sharedInstance()
    // A session that only plays lists neither the earpiece nor a headset to
    // talk into, and plays wherever the system has it.
    guard session.category == .playAndRecord else {
      UIDevice.current.isProximityMonitoringEnabled = false
      channel.invokeMethod("routes", arguments: ["routes": [[String: String]](), "current": NSNull()])
      return
    }
    let output = session.currentRoute.outputs.first
    let inputs = session.availableInputs ?? []
    var routes: [[String: String]] = []
    for input in inputs {
      guard let kind = kind(of: input, playingAt: output) else { continue }
      routes.append(["id": input.uid, "name": input.portName, "kind": kind])
    }
    routes.append(["id": Self.speaker, "name": "", "kind": "speaker"])
    let current = current(of: output, among: inputs)
    UIDevice.current.isProximityMonitoringEnabled = output?.portType == .builtInReceiver
    channel.invokeMethod("routes", arguments: ["routes": routes, "current": current as Any])
  }

  private func kind(
    of input: AVAudioSessionPortDescription,
    playingAt output: AVAudioSessionPortDescription?
  ) -> String? {
    switch input.portType {
    case .builtInMic:
      // Headphones without a microphone take the earpiece's place.
      if output?.portType == .headphones { return "wiredHeadset" }
      return UIDevice.current.userInterfaceIdiom == .phone ? "earpiece" : nil
    case .headsetMic:
      return "wiredHeadset"
    case .bluetoothHFP, .bluetoothLE:
      return "bluetooth"
    default:
      return "unknown"
    }
  }

  private func current(
    of output: AVAudioSessionPortDescription?,
    among inputs: [AVAudioSessionPortDescription]
  ) -> String? {
    guard let output else { return nil }
    func input(_ type: AVAudioSession.Port) -> String? {
      inputs.first(where: { $0.portType == type })?.uid
    }
    switch output.portType {
    case .builtInSpeaker:
      return Self.speaker
    case .builtInReceiver:
      return input(.builtInMic)
    case .headphones:
      return input(.headsetMic) ?? input(.builtInMic)
    default:
      return inputs.first(where: { $0.uid == output.uid })?.uid
        ?? inputs.first(where: { $0.portType == output.portType })?.uid
    }
  }
}

/// Keeps the app running in the background for as long as the hub waits for
/// the answer to a refresh token. Suspended, the app loses that answer, and
/// servers that take a refresh token only once, like continuwuity, turn the
/// token down when the app tries it again, which signs the account out.
enum RefreshesInAir {
  private typealias Observer = @convention(c) (Bool) -> Void
  private typealias Observe = @convention(c) (Observer) -> Void

  /// The `hub.framework` the app bundles, which Dart loads as well.
  private static let libraryPath = "@rpath/hub.framework/hub"
  private static var backgroundTask = UIBackgroundTaskIdentifier.invalid

  static func keepAppRunning() {
    guard
      let hub = dlopen(libraryPath, RTLD_NOW),
      let symbol = dlsym(hub, "meteor_observe_refreshes_in_air")
    else {
      NSLog("Meteor: cannot watch token refreshes: %@", dlerror().map { String(cString: $0) } ?? "")
      return
    }
    let observe = unsafeBitCast(symbol, to: Observe.self)
    observe { inAir in
      DispatchQueue.main.async { RefreshesInAir.set(inAir: inAir) }
    }
  }

  private static func set(inAir: Bool) {
    guard inAir else {
      end()
      return
    }
    guard backgroundTask == .invalid else {
      return
    }
    backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Token refresh") {
      end()
    }
  }

  private static func end() {
    guard backgroundTask != .invalid else {
      return
    }
    UIApplication.shared.endBackgroundTask(backgroundTask)
    backgroundTask = .invalid
  }
}
