import AuthenticationServices
import Flutter
import UIKit
import meteor_plugin_support

/// Opens sign-in pages for the `cc.lxy.meteor/browser_sign_in` channel in the
/// system's authentication session, as RFC 8252 asks for an external user
/// agent. The session shares Safari's cookies, passwords and passkeys, and
/// answers with the address the page came back to under the app's scheme, or
/// nil when the user closed it. The system hands a redirect to that scheme to
/// nobody but the session that waits for it, whoever else registered it.
final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
  private var session: ASWebAuthenticationSession?
  private var anchor: ASPresentationAnchor?

  static func register(with registrar: FlutterPluginRegistrar) {
    let channel = FlutterMethodChannel(
      name: "cc.lxy.meteor/browser_sign_in",
      binaryMessenger: registrar.messenger()
    )
    let signIn = BrowserSignIn()
    channel.setMethodCallHandler { call, result in
      signIn.handle(call, result: result)
    }
  }

  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    if call.method == "close" {
      session?.cancel()
      result(nil)
      return
    }
    guard call.method == "open" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard
      let arguments = call.arguments as? [String: Any],
      let address = arguments["url"] as? String,
      let url = URL(string: address),
      let scheme = url.scheme?.lowercased(),
      scheme == "https" || scheme == "http",
      let callbackUri = arguments["callbackUri"] as? String,
      let callbackScheme = URLComponents(string: callbackUri)?.scheme,
      !callbackScheme.isEmpty
    else {
      result(Self.failure("Expected an http or https address and a callback address"))
      return
    }
    open(url: url, callbackScheme: callbackScheme, result: result)
  }

  private func open(url: URL, callbackScheme: String, result: @escaping FlutterResult) {
    guard session == nil else {
      result(FlutterError(
        code: "sign_in_in_progress",
        message: "Another sign-in page is still open",
        details: nil
      ))
      return
    }
    guard let window = PresentingViewController.top()?.view.window else {
      result(Self.failure("No window to open the sign-in page over"))
      return
    }

    let session = ASWebAuthenticationSession(
      url: url,
      callback: .customScheme(callbackScheme)
    ) { [weak self] callback, error in
      DispatchQueue.main.async {
        self?.session = nil
        self?.anchor = nil
        result(Self.answer(callback: callback, error: error))
      }
    }
    session.presentationContextProvider = self
    session.prefersEphemeralWebBrowserSession = false
    self.session = session
    anchor = window
    if !session.start() {
      self.session = nil
      anchor = nil
      result(FlutterError(
        code: "no_browser",
        message: "The authentication session did not start",
        details: nil
      ))
    }
  }

  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    anchor ?? ASPresentationAnchor()
  }

  private static func answer(callback: URL?, error: Error?) -> Any? {
    if let callback {
      return callback.absoluteString
    }
    if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
      return nil
    }
    return failure(error?.localizedDescription ?? "The authentication session ended without an answer")
  }

  private static func failure(_ message: String) -> FlutterError {
    FlutterError(code: "sign_in_failed", message: message, details: nil)
  }
}
