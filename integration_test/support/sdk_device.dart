import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'actor.dart';
import 'e2e_environment.dart';

/// Another device of an [Actor]'s account with real encryption keys, which
/// the actor's plain HTTP cannot play: `native/hub/examples/e2e_device.rs`.
/// It accepts every verification the app asks of it.
class SdkDevice {
  SdkDevice._(this._process, this._replies);

  final Process _process;
  final StreamIterator<String> _replies;

  /// Logs [actor] in on a new device, which also sets up cross-signing.
  static Future<SdkDevice> logIn(Uri homeserver, Actor actor) async {
    final process = await Process.start(E2eEnvironment.sdkDeviceBinary, [
      '$homeserver',
      actor.userId,
      actor.password,
      'SDKDEVICE',
    ]);
    final log = File('${E2eEnvironment.outputDir.path}/sdk-device.log')
        .openWrite();
    process.stderr.listen(log.add);
    final replies = StreamIterator(
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
    );
    final device = SdkDevice._(process, replies);
    await device._nextReply('ready');
    return device;
  }

  Future<void> _nextReply(String expected) async {
    if (!await _replies.moveNext()) {
      throw StateError(
        'the SDK device ended with ${await _process.exitCode}, '
        'see sdk-device.log',
      );
    }
    if (_replies.current != expected) {
      throw StateError('the SDK device said ${_replies.current}');
    }
  }

  Future<void> _run(String command) async {
    _process.stdin.writeln(command);
    await _nextReply('done');
  }

  /// Returns once this device knows the keys of another one, the app's.
  Future<void> waitForOtherDevice() => _run('wait-for-other-device');

  /// Returns once this device has seen the one request for the backup key
  /// the SDK makes when a verification ends. A backup created before that
  /// would reach the app as the answer to it.
  Future<void> waitForBackupKeyRequest() => _run('wait-for-backup-key-request');

  /// Creates the account's key backup without secret storage, so that the
  /// app's recovery state stays the same and nothing makes it ask for the
  /// key: it only gets the key if this device pushes it.
  Future<void> createKeyBackup() => _run('create-backup');

  void close() => _process.kill();
}
