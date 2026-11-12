#if os(iOS)
import Flutter
import UIKit
#elseif os(macOS)
import FlutterMacOS
#endif
import Foundation
import LocalAuthentication

/// The `cc.lxy.meteor/app_lock` channel: asks for Touch ID, Face ID or Optic
/// ID, and on iOS covers the app from when it stops being active until
/// Flutter has drawn again (see `ContentCover`), so that neither the app
/// switcher nor the return shows what it held before.
public final class MeteorAppLockPlugin: NSObject, FlutterPlugin {
  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
    let messenger = registrar.messenger()
    #elseif os(macOS)
    let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/app_lock",
      binaryMessenger: messenger
    )
    registrar.addMethodCallDelegate(MeteorAppLockPlugin(channel: channel), channel: channel)
  }

  #if os(iOS)
  private let switcherCover: AppSwitcherCover
  #endif

  private init(channel: FlutterMethodChannel) {
    #if os(iOS)
    switcherCover = AppSwitcherCover { [weak channel] covering in
      channel?.invokeMethod("covered", arguments: covering)
    }
    #endif
    super.init()
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let arguments = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "biometricKind":
      result(biometricKind())
    case "authenticate":
      authenticate(
        reason: arguments["reason"] as? String ?? "",
        cancelLabel: arguments["cancelLabel"] as? String,
        result: result
      )
    case "hideFromAppSwitcher":
      #if os(iOS)
      switcherCover.isEnabled = arguments["hidden"] as? Bool ?? false
      #endif
      // Mission Control shows windows as they are, like the desktop itself.
      result(nil)
    case "showContent":
      #if os(iOS)
      switcherCover.showContent(covering: arguments["covering"] as? Int)
      #endif
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func biometricKind() -> String? {
    let context = LAContext()
    guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
      return nil
    }
    switch context.biometryType {
    case .touchID:
      return "touchId"
    case .faceID:
      return "faceId"
    case .opticID:
      return "opticId"
    default:
      return nil
    }
  }

  private func authenticate(reason: String, cancelLabel: String?, result: @escaping FlutterResult) {
    let context = LAContext()
    context.localizedCancelTitle = cancelLabel
    // The fallback would be the device passcode, which is not the app's PIN;
    // an empty title leaves the button out.
    context.localizedFallbackTitle = ""
    guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
      result("unavailable")
      return
    }
    context.evaluatePolicy(
      .deviceOwnerAuthenticationWithBiometrics,
      localizedReason: reason
    ) { succeeded, error in
      let outcome = succeeded ? "success" : Self.outcome(of: error)
      DispatchQueue.main.async { result(outcome) }
    }
  }

  private static func outcome(of error: Error?) -> String {
    guard let error = error as? LAError else {
      return "failed"
    }
    switch error.code {
    case .userCancel, .appCancel, .systemCancel, .userFallback:
      return "cancelled"
    case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet:
      return "unavailable"
    default:
      return "failed"
    }
  }
}

#if os(iOS)
/// Puts a blank view over every window while `ContentCover` says so.
private final class AppSwitcherCover {
  var isEnabled: Bool {
    get { state.isEnabled }
    set {
      state.isEnabled = newValue
      apply()
    }
  }

  private var state = ContentCover()
  private var covers: [UIView] = []
  private var observers: [NSObjectProtocol] = []
  private let onCovered: (Int) -> Void

  init(onCovered: @escaping (Int) -> Void) {
    self.onCovered = onCovered
    let center = NotificationCenter.default
    observers = [
      center.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        let covering = self.state.resignedActive()
        self.apply()
        if let covering { self.onCovered(covering) }
      },
      center.addObserver(
        forName: UIApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in self?.state.becameActive() },
    ]
  }

  deinit {
    observers.forEach(NotificationCenter.default.removeObserver)
  }

  func showContent(covering: Int?) {
    state.showContent(covering: covering)
    apply()
  }

  private func apply() {
    if !state.isCovering {
      covers.forEach { $0.removeFromSuperview() }
      covers = []
      return
    }
    guard covers.isEmpty else {
      return
    }
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else {
        continue
      }
      for window in windowScene.windows {
        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = .systemBackground
        window.addSubview(cover)
        covers.append(cover)
      }
    }
  }
}
#endif
