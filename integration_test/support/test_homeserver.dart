import 'dart:async';
import 'dart:io';

import 'actor.dart';
import 'continuwuity.dart';
import 'e2e_environment.dart';
import 'logging_proxy.dart';
import 'remote_homeservers.dart';
import 'web_pages.dart';

/// A throwaway continuwuity for one scenario file, reachable only through a
/// [LoggingProxy] on a port of its own.
///
/// The server runs on this machine, or, when the app runs on another one, on
/// the machine of `tool/e2e/windows.sh`, which starts it through its
/// [RemoteHomeservers]. The proxy is always here, as its stand-ins are the
/// scenario's own functions.
///
/// Another homeserver, such as Synapse for scenarios that need its features,
/// fits by starting it on a Unix socket in [Continuwuity.start] as well;
/// nothing past that point depends on which server runs.
class TestHomeserver {
  TestHomeserver._(this._proxy, this.pages, this._stopServer);

  static Future<TestHomeserver> start() async {
    final remote = E2eEnvironment.remoteHomeservers;
    final (upstream, pages, stopServer) = remote == null
        ? await _startHere()
        : await _startThere(remote);
    final LoggingProxy proxy;
    try {
      proxy = await LoggingProxy.start(
        upstream: upstream,
        logFile: File('${E2eEnvironment.outputDir.path}/requests.jsonl'),
      );
    } catch (_) {
      await stopServer();
      rethrow;
    }
    final homeserver = TestHomeserver._(proxy, pages, stopServer);
    // The first account on a new server becomes its admin and gets an admin
    // room, which must not show up in a scenario's room list.
    try {
      await homeserver.register('server-admin');
    } catch (_) {
      await homeserver.stop();
      rethrow;
    }
    return homeserver;
  }

  static Future<(HttpClient, WebPages, Future<void> Function())>
  _startHere() async {
    final dir = await Directory('${E2eEnvironment.workDir.path}/homeserver')
        .create();
    final pages = await LocalWebPages.start();
    final log = File('${E2eEnvironment.outputDir.path}/homeserver.log')
        .openWrite();
    final Continuwuity server;
    try {
      server = await Continuwuity.start(
        binary: E2eEnvironment.continuwuityBinary,
        dir: dir,
        pagesProxy: pages.proxy,
        log: log,
      );
    } catch (_) {
      await pages.close();
      await log.close();
      rethrow;
    }
    return (
      unixSocketClient(server.socket),
      pages as WebPages,
      () async {
        await server.stop();
        await pages.close();
        await log.close();
      },
    );
  }

  static Future<(HttpClient, WebPages, Future<void> Function())> _startThere(
    RemoteHomeservers remote,
  ) async {
    final server = await remote.start();
    return (server.client(), server.pages as WebPages, server.stop);
  }

  final LoggingProxy _proxy;
  final Future<void> Function() _stopServer;

  /// The web pages this homeserver previews.
  final WebPages pages;

  /// The URL clients connect to.
  Uri get url => _proxy.url;

  RequestLog get requests => _proxy.log;

  /// Makes the app see a server without OAuth 2.0, the only kind it offers a
  /// password login on.
  void hideOAuth() => _proxy.hidesOAuth = true;

  /// Makes the app see an OAuth 2.0 server here that goes as far as handing
  /// out authorization URLs. The test homeserver's own metadata names an
  /// address other than the proxy's, which the sandbox can't reach.
  void offerOAuth() {
    _proxy.standIns['/auth_metadata'] = (_, _) => (
      status: HttpStatus.ok,
      location: null,
      bytes: null,
      json: {
        'issuer': '$url/',
        'authorization_endpoint': '$url/authorize',
        'token_endpoint': '$url/oauth2/token',
        'revocation_endpoint': '$url/oauth2/revoke',
        'registration_endpoint': '$url/oauth2/registration',
        'response_types_supported': ['code'],
        'response_modes_supported': ['query', 'fragment'],
        'grant_types_supported': ['authorization_code', 'refresh_token'],
        'code_challenge_methods_supported': ['S256'],
      },
    );
    _proxy.standIns['/oauth2/registration'] = (_, _) => (
      status: HttpStatus.created,
      location: null,
      bytes: null,
      json: {'client_id': 'meteor'},
    );
  }

  /// Makes the app see `m.login.sso` next to the server's password login, with
  /// [identityProviders] as its `identity_providers`. The test homeserver has
  /// no SSO, so its identity providers sign in at once: their redirect goes
  /// straight back to the app with [loginToken], which the homeserver itself
  /// then checks. [icons] are served by `mxc://` URI to anyone, which the
  /// homeserver's own media repository refuses before a login.
  void offerLegacySso({
    required List<Map<String, String>> identityProviders,
    required String loginToken,
    Map<String, List<int>> icons = const {},
  }) {
    hideOAuth();
    for (final MapEntry(key: mxcUri, value: icon) in icons.entries) {
      final serverAndId = Uri.parse(mxcUri);
      _proxy.standIns['/download/${serverAndId.host}${serverAndId.path}'] = (
        _,
        _,
      ) => (status: HttpStatus.ok, location: null, json: null, bytes: icon);
    }
    _proxy.standIns['/login'] = (method, _) => method != 'GET'
        ? null
        : (
            status: HttpStatus.ok,
            location: null,
            bytes: null,
            json: {
              'flows': [
                {'type': 'm.login.password'},
                {'type': 'm.login.token'},
                {
                  'type': 'm.login.sso',
                  'identity_providers': identityProviders,
                },
              ],
            },
          );
    for (final provider in identityProviders) {
      _proxy.standIns['/login/sso/redirect/${provider['id']}'] = (_, url) {
        final back = Uri.parse(url.queryParameters['redirectUrl']!);
        return (
          status: HttpStatus.found,
          json: null,
          bytes: null,
          location: back.replace(
            queryParameters: {
              ...back.queryParameters,
              'loginToken': loginToken,
            },
          ),
        );
      };
    }
  }

  /// Answers requests to paths ending in [pathEnding] with a server error for
  /// as long as [fails] holds.
  void failWhile(String pathEnding, bool Function() fails) {
    _proxy.standIns[pathEnding] = (_, _) => fails()
        ? (
            status: HttpStatus.serviceUnavailable,
            json: {'errcode': 'M_UNKNOWN', 'error': 'Unavailable'},
            bytes: null,
            location: null,
          )
        : null;
  }

  /// Refuses every message sent for as long as [refuses] holds.
  void refuseMessagesWhile(bool Function() refuses) {
    _proxy.standIns[''] = (_, url) =>
        refuses() && url.path.contains('/send/m.room.message/')
        ? (
            status: HttpStatus.forbidden,
            json: {'errcode': 'M_FORBIDDEN', 'error': 'Refused'},
            bytes: null,
            location: null,
          )
        : null;
  }

  /// Makes every login of the app answer with [additions] on top of what the
  /// server answers.
  void addToLoginResponses(Map<String, Object?> additions) =>
      _proxy.loginResponseAdditions = additions;

  Future<Actor> register(String localpart) => Actor.register(
    homeserver: url,
    localpart: localpart,
    registrationToken: Continuwuity.registrationToken,
  );

  Future<void> stop() async {
    await _proxy.stop();
    await _stopServer();
  }
}
