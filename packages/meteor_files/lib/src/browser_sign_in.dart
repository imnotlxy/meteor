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

/// The address a sign-in page comes back to under a scheme of the app, with
/// the `state` its attempt put into the query.
class BrowserSignInCallback {
  final String uri;
  final String state;

  const BrowserSignInCallback({required this.uri, required this.state});
}

/// What Android's notification says while it keeps the app running for a
/// page that comes back to an address the app listens on.
class BrowserSignInNotice {
  /// The name of the notification channel.
  final String channel;
  final String title;

  const BrowserSignInNotice({required this.channel, required this.title});
}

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

  /// Opens [url] and returns the address the page came back to, which is the
  /// one of [callback] with what the page added to it. Returns null when the
  /// user closed the page or came back to the app without it having
  /// finished, and when [close] ended it.
  ///
  /// Android goes by the scheme its manifest claims, so the one of
  /// [callback] has to be that one, and takes nothing but that address with
  /// that state.
  ///
  /// Without a [callback] the page comes back to an address the app listens
  /// on. Only Android opens such a page, and keeps the app running for it
  /// under [notice], which it then needs.
  static Future<String?> open({
    required String url,
    BrowserSignInCallback? callback,
    BrowserSignInNotice? notice,
  }) {
    return withPlatformErrors(
      () => _channel.invokeMethod<String>('open', {
        'url': url,
        'callbackUri': callback?.uri,
        'callbackState': callback?.state,
        if (callback == null) 'noticeChannel': notice?.channel,
        if (callback == null) 'noticeTitle': notice?.title,
      }),
      _errorOf,
    );
  }

  /// The scheme Android's manifest claims for pages to come back to, which
  /// the app's build chooses, or null where nothing claims one.
  static Future<String?> appScheme() {
    return withPlatformErrors(
      () => _channel.invokeMethod<String>('scheme'),
      _errorOf,
    );
  }

  /// Ends the open sign-in, if there is one, as if the user had closed its
  /// page.
  static Future<void> close() {
    return withPlatformErrors(
      () => _channel.invokeMethod<void>('close'),
      _errorOf,
    );
  }

  static BrowserSignInError _errorOf(String code) => switch (code) {
    'no_browser' => BrowserSignInError.noBrowser,
    'sign_in_in_progress' => BrowserSignInError.inProgress,
    _ => BrowserSignInError.failed,
  };
}
