import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'e2e_environment.dart';
import 'processes.dart';

/// A process of its own that resolves pushes on the app's data directory
/// while the app runs, as Linux's `meteor-unifiedpush` and Android's push
/// handler in a process of its own do: a `meteor-headless` process that is
/// only ever asked to `fetch_notification`.
class NotificationProcess {
  NotificationProcess._(this._process);

  final Process _process;
  final _ready = Completer<void>();
  var _nextCommand = 1;

  static Future<NotificationProcess> start() async {
    final process = await startProcess(E2eEnvironment.headlessBinary, const []);
    final log = File(
      '${E2eEnvironment.outputDir.path}/notification-process.log',
    ).openWrite();
    process.stderr.listen(log.add);
    final started = NotificationProcess._(process);
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(started._onLine);
    await started._ready.future;
    return started;
  }

  void _onLine(String line) {
    final message = jsonDecode(line) as Map<String, Object?>;
    if (message['event'] == 'ready' && !_ready.isCompleted) {
      _ready.complete();
    }
  }

  /// Has the process resolve the push of [eventId], and wait for the key of
  /// an event it can't read for as long as an extension gets to.
  void fetch({
    required String dataDir,
    required String roomId,
    required String eventId,
  }) => _process.stdin.writeln(
    jsonEncode({
      'id': _nextCommand++,
      'cmd': 'fetch_notification',
      'args': {'dataDir': dataDir, 'roomId': roomId, 'eventId': eventId},
    }),
  );

  Future<void> close() async {
    _process.kill();
    await _process.exitCode;
  }
}
