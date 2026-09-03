import 'package:meteor/models/json.dart';

/// Login flows supported by a homeserver, resolved from a server name or URL.
class LoginTypes {
  final String homeserverUrl;
  final bool supportsPassword;
  final bool supportsSso;

  /// When true, OAuth 2.0 aware clients must only offer the SSO flow and
  /// suppress the password form even if the server also supports it.
  final bool ssoOauthAwarePreferred;
  final List<SsoIdentityProvider> ssoIdentityProviders;

  const LoginTypes({
    required this.homeserverUrl,
    required this.supportsPassword,
    required this.supportsSso,
    required this.ssoOauthAwarePreferred,
    required this.ssoIdentityProviders,
  });

  factory LoginTypes.fromJson(JsonMap json) {
    return LoginTypes(
      homeserverUrl: json.string('homeserverUrl'),
      supportsPassword: json.boolean('supportsPassword'),
      supportsSso: json.boolean('supportsSso'),
      ssoOauthAwarePreferred: json.boolean('ssoOauthAwarePreferred'),
      ssoIdentityProviders: json.list(
        'ssoIdentityProviders',
        SsoIdentityProvider.fromJson,
      ),
    );
  }
}

class SsoIdentityProvider {
  final String id;
  final String name;

  const SsoIdentityProvider({required this.id, required this.name});

  factory SsoIdentityProvider.fromJson(JsonMap json) {
    return SsoIdentityProvider(
      id: json.string('id'),
      name: json.string('name'),
    );
  }
}

/// Authorization URL for an OAuth login started with `oauth_login`.
class OAuthLoginUrl {
  final String authUrl;

  /// On mobile platforms the in-app webview needs this to know which
  /// navigation URL to intercept as the OAuth redirect.
  final String? redirectUri;

  const OAuthLoginUrl({required this.authUrl, this.redirectUri});

  factory OAuthLoginUrl.fromJson(JsonMap json) {
    return OAuthLoginUrl(
      authUrl: json.string('authUrl'),
      redirectUri: json.stringOrNull('redirectUri'),
    );
  }
}
