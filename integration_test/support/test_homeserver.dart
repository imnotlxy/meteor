import 'dart:async';
import 'dart:io';

import 'actor.dart';
import 'e2e_environment.dart';
import 'logging_proxy.dart';
import 'web_pages.dart';

/// A throwaway continuwuity for one scenario file, reachable only through a
/// [LoggingProxy] on a port of its own.
///
/// Another homeserver, such as Synapse for scenarios that need its features,
/// fits by starting it on a Unix socket in [start] as well; nothing past that
/// point depends on which server runs.
class TestHomeserver {
  TestHomeserver._(this._process, this._proxy, this._logSink, this.pages);

  static const registrationToken = 'meteor-e2e';

  static Future<TestHomeserver> start() async {
    final dir = await Directory('${E2eEnvironment.workDir.path}/homeserver')
        .create();
    final socket = '${dir.path}/homeserver.sock';
    final config = File('${dir.path}/continuwuity.toml');
    final pages = await WebPages.start();
    await config.writeAsString('''
[global]
server_name = "localhost"
database_path = "${dir.path}/data"
unix_socket_path = "$socket"
allow_federation = false
allow_registration = true
registration_token = "$registrationToken"
allow_encryption = true
max_request_size = 1073741824
allow_announcements_check = false
force_disable_first_run_mode = true
new_user_displayname_suffix = ""
rocksdb_direct_io = false
log = "warn"
# Link previews read only the pages the scenarios serve themselves, never
# the web.
url_preview_domain_explicit_allowlist = ["${WebPages.host}"]
ip_range_denylist = []

[global.proxy]
by_domain = [{ url = "${pages.proxy}", include = ["${WebPages.host}"] }]
''');

    final socketAppeared = dir
        .watch(events: FileSystemEvent.create)
        .firstWhere((event) => event.path == socket);
    final process = await Process.start(E2eEnvironment.continuwuityBinary, [
      '-c',
      config.path,
    ]);
    final logSink = File('${E2eEnvironment.outputDir.path}/homeserver.log')
        .openWrite();
    process.stdout.listen(logSink.add);
    process.stderr.listen(logSink.add);

    try {
      await Future.any([socketAppeared, process.exitCode]);
      await _untilServing(process, socket);
    } catch (_) {
      process.kill();
      await pages.close();
      rethrow;
    }

    final proxy = await LoggingProxy.start(
      upstreamSocket: socket,
      logFile: File('${E2eEnvironment.outputDir.path}/requests.jsonl'),
    );
    final homeserver = TestHomeserver._(process, proxy, logSink, pages);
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

  /// A socket file only shows that the server has bound it, so readiness is
  /// an answer to a real request. Until the server listens, connecting fails
  /// at once, and no event marks the moment, so this retries back to back.
  static Future<void> _untilServing(Process process, String socket) async {
    int? exitCode;
    unawaited(process.exitCode.then((code) => exitCode = code));
    final client = unixSocketClient(socket);
    try {
      while (exitCode == null) {
        try {
          final request = await client.getUrl(
            Uri.parse('http://homeserver/_matrix/client/versions'),
          );
          final response = await request.close();
          await response.drain<void>();
          if (response.statusCode != HttpStatus.ok) {
            throw StateError('homeserver answered ${response.statusCode}');
          }
          return;
        } on IOException {
          continue;
        }
      }
      throw StateError('homeserver exited with $exitCode at startup');
    } finally {
      client.close(force: true);
    }
  }

  final Process _process;
  final LoggingProxy _proxy;
  final IOSink _logSink;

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
    registrationToken: registrationToken,
  );

  Future<void> stop() async {
    await _proxy.stop();
    _process.kill();
    await _process.exitCode;
    await pages.close();
    await _logSink.close();
  }
}
