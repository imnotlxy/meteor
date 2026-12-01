import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'actor.dart';
import 'e2e_environment.dart';
import 'processes.dart';

/// Another device of an [Actor]'s account with real encryption keys, which
/// the actor's plain HTTP cannot play: a `meteor-headless` process, spoken to
/// as `native/headless/PROTOCOL.md` describes. It accepts every verification
/// of its own account, and those of other users if asked to, confirms the
/// emoji, and confirms that the app scanned the QR code it shows.
class HeadlessDevice {
  HeadlessDevice._(this._process, this._log, this._acceptsOtherUsers);

  final Process _process;

  /// Its stderr, and what the scenario said to it and heard about its
  /// verifications, which is what a stuck verification is told by.
  final IOSink _log;
  final bool _acceptsOtherUsers;
  final _answers = <int, Completer<Object?>>{};
  final _events = StreamController<Map<String, Object?>>.broadcast();
  final _flowsTakenCareOf = <String>{};
  Map<String, Object?>? _cancellation;
  var _nextCommand = 1;

  /// Logs [actor] in on a new device, which also sets up cross-signing.
  /// [acceptsOtherUsers] has it accept other users' requests to verify
  /// [actor] as well.
  static Future<HeadlessDevice> logIn(
    Uri homeserver,
    Actor actor, {
    bool acceptsOtherUsers = false,
  }) async {
    final process = await startProcess(E2eEnvironment.headlessBinary, const []);
    final log = File('${E2eEnvironment.outputDir.path}/headless-device.log')
        .openWrite();
    process.stderr.listen(log.add);
    final device = HeadlessDevice._(process, log, acceptsOtherUsers);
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
      if (message['event'] == 'verification_status') {
        _note('flows ${jsonEncode((message['data']! as Map)['flows'])}');
      }
      _events.add(message);
      return;
    }
    final answer = _answers.remove(message['id']);
    if (message['error'] case final Object error) {
      _note('command ${message['id']} failed: $error');
      answer?.completeError(StateError('the headless device said $error'));
    } else {
      answer?.complete(message['ok']);
    }
  }

  Future<Map<String, Object?>> _nextEvent(String name) =>
      _events.stream.firstWhere((event) => event['event'] == name);

  Future<Object?> _run(
    String command, [
    Map<String, Object?> args = const {},
    List<int>? payload,
  ]) {
    final id = _nextCommand++;
    final answer = _answers[id] = Completer<Object?>();
    // A login's arguments hold the password.
    if (command != 'login') {
      _note('command $id: $command ${jsonEncode(args)}');
    }
    _process.stdin.writeln(
      jsonEncode({
        'id': id,
        'cmd': command,
        'args': args,
        if (payload != null) 'payload': base64Encode(payload),
      }),
    );
    return answer.future;
  }

  void _note(String line) =>
      _log.writeln('scenario ${DateTime.now().toIso8601String()}: $line');

  void _takeCareOfFlows(Object? status) {
    final flows = (status! as Map<String, Object?>)['flows']! as List<Object?>;
    for (final flow in flows.cast<Map<String, Object?>>()) {
      if (flow['cancellation'] case final Map<String, Object?> cancellation) {
        _cancellation = cancellation;
      }
      final step = switch (flow['state']) {
        'requested'
            when (flow['isSelfVerification'] == true || _acceptsOtherUsers) &&
                flow['weStarted'] == false =>
          'accept_sas_verification',
        'readyToCompare' => 'confirm_sas_verification',
        'qrScanned' => 'confirm_qr_verification',
        _ => null,
      };
      if (step != null && _flowsTakenCareOf.add('$step ${flow['flowId']}')) {
        _run(step, {'userId': flow['userId'], 'flowId': flow['flowId']});
      }
    }
  }

  /// Why the last flow this device heard of as cancelled was, as
  /// `verification_status` tells it, or `null` while none was.
  Map<String, Object?>? get cancellation => _cancellation;

  /// Returns once this device's room list has the room [roomId], looking
  /// again whenever the list changes.
  Future<void> waitForRoom(String roomId) async {
    final changes = StreamIterator(
      _events.stream.where((event) => event['event'] == 'room_list_changed'),
    );
    try {
      while (true) {
        final rooms = await _run('room_list') as List<Object?>;
        if (rooms.any((room) => (room! as Map)['id'] == roomId)) {
          return;
        }
        if (!await changes.moveNext()) {
          throw StateError('the headless device ended');
        }
      }
    } finally {
      await changes.cancel();
    }
  }

  /// Sends [body] to [roomId] from this device, encrypted in an encrypted
  /// room, as the app's composer does.
  Future<void> sendText(String roomId, String body) async {
    await _run('send_message', {
      'roomId': roomId,
      'body': body,
      'mentions': const <String>[],
    });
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

  /// Asks the device [waitForOtherDevice] found to verify with this one,
  /// saying it can scan QR codes if [canScanQrCode].
  Future<void> requestVerification({bool canScanQrCode = false}) async {
    final status = await _run('verification_status') as Map<String, Object?>;
    final devices = (status['devices']! as List<Object?>)
        .cast<Map<String, Object?>>();
    final other = devices.firstWhere(
      (device) => device['isCurrentDevice'] == false,
    );
    await _run('start_sas_verification', {
      'deviceId': other['deviceId'],
      'canScanQrCode': canScanQrCode,
    });
  }

  /// The modules of the QR code this device shows, once it shows one: the
  /// side of the square, and its modules row by row, dark ones true.
  Future<({int size, List<bool> modules})> shownQrCode() async {
    ({int size, List<bool> modules})? shown(Object? status) {
      final flows =
          (status! as Map<String, Object?>)['flows']! as List<Object?>;
      for (final flow in flows.cast<Map<String, Object?>>()) {
        if (flow['qrCode'] case {
          'size': final int size,
          'modules': final String modules,
        }) {
          return (
            size: size,
            modules: [for (final unit in modules.codeUnits) unit == 0x31],
          );
        }
      }
      return null;
    }

    final changes = _events.stream
        .where((event) => event['event'] == 'verification_status')
        .map((event) => shown(event['data']))
        .firstWhere((code) => code != null);
    if (shown(await _run('verification_status')) case final code?) {
      unawaited(changes.catchError((_) => null));
      return code;
    }
    return (await changes)!;
  }

  /// Hands the [code] a camera read to the one flow this device is in, and
  /// returns what came of it, as `scan_qr_verification` names it.
  Future<String> scanQrCode(List<int> code) async {
    final status = await _run('verification_status') as Map<String, Object?>;
    final flow = (status['flows']! as List<Object?>)
        .cast<Map<String, Object?>>()
        .single;
    return await _run('scan_qr_verification', {
      'userId': flow['userId'],
      'flowId': flow['flowId'],
    }, code) as String;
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
