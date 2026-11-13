import 'package:meteor/models/json.dart';

/// Login flows supported by a homeserver, resolved from a server name or URL.
class LoginTypes {
  final String homeserverUrl;
  final bool supportsPassword;
  final bool supportsSso;

  /// Whether SSO goes through OAuth 2.0 rather than `m.login.sso`.
  final bool supportsOauth;

  /// When true, OAuth 2.0 aware clients must only offer the SSO flow and
  /// suppress the password form even if the server also supports it.
  final bool ssoOauthAwarePreferred;
  final List<SsoIdentityProvider> ssoIdentityProviders;

  /// This device can sign in by scanning the QR code of one that already
  /// is, ...
  final bool supportsQrLogin;

  /// ... and can show a code for that device to scan as well.
  final bool qrLoginCanShow;

  /// Whether the OAuth 2.0 login can start at the server's registration, for
  /// a user who has no account there yet.
  final bool supportsRegistration;

  /// Set when signing in would go without HTTPS, which the user is asked
  /// about first.
  final InsecureHomeserver? insecure;

  const LoginTypes({
    required this.homeserverUrl,
    required this.supportsPassword,
    required this.supportsSso,
    required this.supportsOauth,
    required this.ssoOauthAwarePreferred,
    required this.ssoIdentityProviders,
    this.supportsQrLogin = false,
    this.qrLoginCanShow = false,
    required this.supportsRegistration,
    this.insecure,
  });

  factory LoginTypes.fromJson(JsonMap json) {
    return LoginTypes(
      homeserverUrl: json.string('homeserverUrl'),
      supportsPassword: json.boolean('supportsPassword'),
      supportsSso: json.boolean('supportsSso'),
      supportsOauth: json.boolean('supportsOauth'),
      ssoOauthAwarePreferred: json.boolean('ssoOauthAwarePreferred'),
      ssoIdentityProviders: json.list(
        'ssoIdentityProviders',
        SsoIdentityProvider.fromJson,
      ),
      supportsQrLogin: json.boolean('supportsQrLogin'),
      qrLoginCanShow: json.boolean('qrLoginCanShow'),
      supportsRegistration: json.boolean('supportsRegistration'),
      insecure: enumFromJsonOrNull(
        InsecureHomeserver.values,
        json.stringOrNull('insecure'),
      ),
    );
  }
}

/// Why signing in to a homeserver would go without HTTPS.
enum InsecureHomeserver {
  /// The homeserver is at a plain HTTP address off this device.
  plaintext,

  /// The server name was looked up over HTTPS, and it names a homeserver
  /// without it.
  downgraded,
}

class SsoIdentityProvider {
  final String id;
  final String name;

  /// An `mxc://` URI, for [Hub.ssoProviderIcon].
  final String? icon;

  const SsoIdentityProvider({required this.id, required this.name, this.icon});

  factory SsoIdentityProvider.fromJson(JsonMap json) {
    return SsoIdentityProvider(
      id: json.string('id'),
      name: json.string('name'),
      icon: json.stringOrNull('icon'),
    );
  }
}

/// Where a browser login started with `oauth_login` or `sso_login` goes.
class BrowserLoginUrl {
  /// Names this login to [Hub.oauthAbortLogin] and [Hub.oauthRedirect], and in
  /// the `login_completed` event that ends it.
  final int attempt;
  final String authUrl;

  /// Where the page comes back to when the app has to take the redirect
  /// itself, as on mobile platforms, whose authentication session watches
  /// for the scheme of it.
  final String? redirectUri;

  /// The `state` the page brings back to [redirectUri], which tells the
  /// redirect of this login from any other.
  final String? redirectState;

  const BrowserLoginUrl({
    required this.attempt,
    required this.authUrl,
    this.redirectUri,
    this.redirectState,
  });

  factory BrowserLoginUrl.fromJson(JsonMap json) {
    return BrowserLoginUrl(
      attempt: json.integer('attempt'),
      authUrl: json.string('authUrl'),
      redirectUri: json.stringOrNull('redirectUri'),
      redirectState: json.stringOrNull('redirectState'),
    );
  }
}

/// What the browser shows once a login came back to the app, in the app's
/// language.
class BrowserLoginPage {
  final String finishingTitle;
  final String successTitle;
  final String successMessage;
  final String failureTitle;
  final String failureMessage;

  const BrowserLoginPage({
    required this.finishingTitle,
    required this.successTitle,
    required this.successMessage,
    required this.failureTitle,
    required this.failureMessage,
  });

  JsonMap toJson() => {
    'finishingTitle': finishingTitle,
    'successTitle': successTitle,
    'successMessage': successMessage,
    'failureTitle': failureTitle,
    'failureMessage': failureMessage,
  };
}
