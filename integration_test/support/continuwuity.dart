import 'dart:async';
import 'dart:io';

import 'logging_proxy.dart';
import 'web_pages.dart';

/// A throwaway continuwuity on a Unix socket in a directory of its own.
///
/// Pure `dart:io`, as it runs in the scenario's process when the server is on
/// the same machine, and in `tool/e2e/windows/launcher.dart` when the app is
/// on another one.
class Continuwuity {
  Continuwuity._(this._process, this.socket);

  static const registrationToken = 'meteor-e2e';

  final Process _process;

  /// Where the server listens for HTTP.
  final String socket;

  /// Starts a server keeping its data in [dir], logging to [log], and
  /// previewing [WebPages.host] through [pagesProxy].
  static Future<Continuwuity> start({
    required String binary,
    required Directory dir,
    required Uri pagesProxy,
    required IOSink log,
  }) async {
    final socket = '${dir.path}/homeserver.sock';
    final config = File('${dir.path}/continuwuity.toml');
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
by_domain = [{ url = "$pagesProxy", include = ["${WebPages.host}"] }]
''');

    final socketAppeared = dir
        .watch(events: FileSystemEvent.create)
        .firstWhere((event) => event.path == socket);
    final process = await Process.start(binary, ['-c', config.path]);
    process.stdout.listen(log.add);
    process.stderr.listen(log.add);
    try {
      await Future.any([socketAppeared, process.exitCode]);
      await _untilServing(process, socket);
    } catch (_) {
      process.kill();
      rethrow;
    }
    return Continuwuity._(process, socket);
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

  Future<void> stop() async {
    _process.kill();
    await _process.exitCode;
  }
}
