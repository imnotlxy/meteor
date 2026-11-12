import 'package:flutter/services.dart';
import 'package:meteor_plugin_support/meteor_plugin_support.dart';

/// Why a sign-in page could not be opened, or ended without an answer.
enum BrowserSignInError {
  /// The system has no browser to open the page in.
  noBrowser,

  /// Another sign-in page is still open.
  inProgress,

  /// The page could not be opened, or the app lost it on the way.
  failed,
}

typedef BrowserSignInException = PlatformCallException<BrowserSignInError>;

/// Opens a sign-in page outside the app, as RFC 8252 asks of native apps: in
/// an `ASWebAuthenticationSession` on iOS and in a Custom Tab of the default
/// browser on Android, or that browser itself if it has no Custom Tabs. Both
/// share the browser's cookies, passwords and passkeys, and show the address
/// of the page. Other platforms have no implementation.
class BrowserSignIn {
  BrowserSignIn._();

  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/browser_sign_in',
  );

  /// Opens [url] and returns the address the page came back to, which is one
  /// under [callbackScheme]. Returns null when the user closed the page or
  /// came back to the app without it having finished.
  ///
  /// Android goes by the scheme its manifest claims, so [callbackScheme] has
  /// to be that one.
  static Future<String?> open({
    required String url,
    required String callbackScheme,
  }) {
    return withPlatformErrors(
      () => _channel.invokeMethod<String>('open', {
        'url': url,
        'callbackScheme': callbackScheme,
      }),
      _errorOf,
    );
  }

  static BrowserSignInError _errorOf(String code) => switch (code) {
    'no_browser' => BrowserSignInError.noBrowser,
    'sign_in_in_progress' => BrowserSignInError.inProgress,
    _ => BrowserSignInError.failed,
  };
}
