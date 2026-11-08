import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'actor.dart';
import 'e2e_environment.dart';

/// Another device of an [Actor]'s account with real encryption keys, which
/// the actor's plain HTTP cannot play: a `meteor-headless` process, spoken to
/// as `native/headless/PROTOCOL.md` describes. It accepts every verification
/// of its own account, and those of other users if asked to, and confirms the
/// emoji.
class HeadlessDevice {
  HeadlessDevice._(this._process, this._acceptsOtherUsers);

  final Process _process;
  final bool _acceptsOtherUsers;
  final _answers = <int, Completer<Object?>>{};
  final _events = StreamController<Map<String, Object?>>.broadcast();
  final _flowsTakenCareOf = <String>{};
  var _nextCommand = 1;

  /// Logs [actor] in on a new device, which also sets up cross-signing.
  /// [acceptsOtherUsers] has it accept other users' requests to verify
  /// [actor] as well.
  static Future<HeadlessDevice> logIn(
    Uri homeserver,
    Actor actor, {
    bool acceptsOtherUsers = false,
  }) async {
    final process = await Process.start(
      E2eEnvironment.headlessBinary,
      const [],
    );
    final log = File('${E2eEnvironment.outputDir.path}/headless-device.log')
        .openWrite();
    process.stderr.listen(log.add);
    final device = HeadlessDevice._(process, acceptsOtherUsers);
    final ready = device._nextEvent('ready');
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(device._onLine);
    await ready;
    final dataDir = await E2eEnvironment.workDir
        .createTemp('headless-device')
        .then((directory) => directory.path);
    final restored = device._nextEvent('session_restored');
    await device._run('configure_storage', {'dataDir': dataDir});
    await restored;
    await device._run('login', {
      'homeserverUrl': '$homeserver',
      'username': actor.userId,
      'password': actor.password,
      'deviceId': 'HEADLESSDEVICE',
    });
    device._events.stream
        .where((event) => event['event'] == 'verification_status')
        .listen((event) => device._takeCareOfFlows(event['data']));
    await device._run('start_sync');
    return device;
  }

  void _onLine(String line) {
    final message = jsonDecode(line) as Map<String, Object?>;
    if (message.containsKey('event')) {
      _events.add(message);
      return;
    }
    final answer = _answers.remove(message['id']);
    if (message['error'] case final Object error) {
      answer?.completeError(StateError('the headless device said $error'));
    } else {
      answer?.complete(message['ok']);
    }
  }

  Future<Map<String, Object?>> _nextEvent(String name) =>
      _events.stream.firstWhere((event) => event['event'] == name);

  Future<Object?> _run(String command, [Map<String, Object?> args = const {}]) {
    final id = _nextCommand++;
    final answer = _answers[id] = Completer<Object?>();
    _process.stdin.writeln(
      jsonEncode({'id': id, 'cmd': command, 'args': args}),
    );
    return answer.future;
  }

  void _takeCareOfFlows(Object? status) {
    final flows = (status! as Map<String, Object?>)['flows']! as List<Object?>;
    for (final flow in flows.cast<Map<String, Object?>>()) {
      final step = switch (flow['state']) {
        'requested'
            when (flow['isSelfVerification'] == true || _acceptsOtherUsers) &&
                flow['weStarted'] == false =>
          'accept_sas_verification',
        'readyToCompare' => 'confirm_sas_verification',
        _ => null,
      };
      if (step != null && _flowsTakenCareOf.add('$step ${flow['flowId']}')) {
        _run(step, {'userId': flow['userId'], 'flowId': flow['flowId']});
      }
    }
  }

  /// Returns once this device knows the keys of another one, the app's.
  Future<void> waitForOtherDevice() async {
    bool knowsAnother(Object? status) =>
        ((status! as Map<String, Object?>)['devices']! as List<Object?>)
            .length >
        1;
    final changes = _events.stream
        .where((event) => event['event'] == 'verification_status')
        .where((event) => knowsAnother(event['data']))
        .first;
    if (knowsAnother(await _run('verification_status'))) {
      unawaited(changes.catchError((_) => const <String, Object?>{}));
      return;
    }
    await changes;
  }

  /// Asks the device [waitForOtherDevice] found to verify with this one.
  Future<void> requestVerification() async {
    final status = await _run('verification_status') as Map<String, Object?>;
    final devices = (status['devices']! as List<Object?>)
        .cast<Map<String, Object?>>();
    final other = devices.firstWhere(
      (device) => device['isCurrentDevice'] == false,
    );
    await _run('start_sas_verification', {'deviceId': other['deviceId']});
  }

  /// Returns once this device has seen the one request for the backup key
  /// every device makes when a verification ends. A backup created before
  /// that would reach the app as the answer to it.
  Future<void> waitForBackupKeyRequest() => _run('wait_for_backup_key_request');

  /// Creates the account's key backup without secret storage, so that the
  /// app's recovery state stays the same and nothing makes it ask for the
  /// key: it only gets the key if this device pushes it.
  Future<void> createKeyBackup() => _run('create_key_backup');

  /// Replaces the account's cross-signing identity, for its contacts to see.
  Future<void> resetIdentity(String password) async {
    final step = await _run('start_identity_reset') as Map<String, Object?>;
    if (step['kind'] == 'passwordRequired') {
      await _run('submit_identity_reset_password', {'password': password});
    }
  }

  void close() => _process.kill();
}
