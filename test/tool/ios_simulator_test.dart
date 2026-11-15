// A run on the iOS simulator has a device of its own, which it boots and
// shuts down again only if it was not running, and never one a device session
// claimed: the Mac's other simulators hold the data of whatever else used
// them. tool/e2e/ios/simulator.sh is checked here against an xcrun and a
// plutil of its own.

@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

late Directory _home;
late Directory _bin;

File get _devices => File('${_home.path}/devices');
File get _calls => File('${_home.path}/calls');

const _otherDevice =
    '    iPhone 17 (182DE45E-93F0-438D-9B16-754F25540CA3) (Booted) ';
const _udid = 'E495F5E8-DE86-4C1C-8A7A-EFE8963A895E';

String _ownDevice(String state) => '    Meteor E2E ($_udid) ($state) ';

/// Keeps the devices in a file of `simctl list` lines, and logs each command
/// that changes one.
const _xcrun = r'''#!/usr/bin/env bash
devices=$HOME/devices
[ "$1" = simctl ] || exit 1
shift
set_state() {
  sed -i "s/($1) ([A-Za-z ]*)/($1) ($2)/" "$devices"
}
case $1 in
  list)
    echo '== Devices =='
    echo '-- iOS 27.2 --'
    cat "$devices"
    ;;
  create)
    echo "create $2 $3" >>"$HOME/calls"
    echo "    $2 (E495F5E8-DE86-4C1C-8A7A-EFE8963A895E) (Shutdown) " >>"$devices"
    ;;
  bootstatus)
    echo "boot $2" >>"$HOME/calls"
    set_state "$2" Booted
    ;;
  shutdown)
    echo "shutdown $2" >>"$HOME/calls"
    set_state "$2" Shutdown
    ;;
  *) exit 1 ;;
esac
''';

/// What the run asks of macOS's plutil: `-extract <key path> raw -o - <file>`
/// of a JSON file.
const _plutil = r'''#!/usr/bin/env bash
exec python3 -c '
import json, sys
value = json.load(open(sys.argv[2]))
for key in sys.argv[1].split("."):
    if not isinstance(value, dict) or key not in value:
        sys.exit(1)
    value = value[key]
print(value)
' "$2" "$6"
''';

Map<String, String> get _environment => {
  'HOME': _home.path,
  'AGENT_DEVICE_STATE_DIR': '${_home.path}/agent-device',
  'PATH': '${_bin.path}:${Platform.environment['PATH']}',
};

Future<void> _install(String name, String script) async {
  final file = File('${_bin.path}/$name')..writeAsStringSync(script);
  expect((await Process.run('chmod', ['+x', file.path])).exitCode, 0);
}

class _Run {
  _Run(this.process) {
    process.stderr.transform(utf8.decoder).listen(_stderr.write);
    firstLine = process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .first
        .then<String?>((line) => line, onError: (_) => null);
  }

  final Process process;
  final _stderr = StringBuffer();
  late final Future<String?> firstLine;

  String get stderr => _stderr.toString();
}

Future<_Run> _simulator() async => _Run(
  await Process.start('bash', [
    '-c',
    File('tool/e2e/ios/simulator.sh').readAsStringSync(),
    'simulator.sh',
    'Meteor E2E',
  ], environment: _environment),
);

List<String> get _recordedCalls =>
    _calls.existsSync() ? _calls.readAsLinesSync() : [];

void main() {
  setUp(() async {
    _home = Directory.systemTemp.createTempSync('meteor-ios-simulator-');
    _bin = Directory('${_home.path}/bin')..createSync();
    await _install('xcrun', _xcrun);
    await _install('plutil', _plutil);
  });

  tearDown(() => _home.deleteSync(recursive: true));

  test('makes its own device, boots it and shuts it down at the end', () async {
    _devices.writeAsStringSync('$_otherDevice\n');
    final run = await _simulator();
    expect(await run.firstLine, 'ready $_udid', reason: run.stderr);

    await run.process.stdin.close();

    expect(await run.process.exitCode, 0, reason: run.stderr);
    expect(_recordedCalls, [
      'create Meteor E2E com.apple.CoreSimulator.SimDeviceType.iPhone-17',
      'boot $_udid',
      'shutdown $_udid',
    ]);
    expect(_devices.readAsLinesSync(), [_otherDevice, _ownDevice('Shutdown')]);
  });

  test('shuts the device down when it is stopped', () async {
    _devices.writeAsStringSync('${_ownDevice('Shutdown')}\n');
    final run = await _simulator();
    expect(await run.firstLine, 'ready $_udid', reason: run.stderr);

    run.process.kill();

    expect(await run.process.exitCode, 143, reason: run.stderr);
    expect(_recordedCalls, ['boot $_udid', 'shutdown $_udid']);
  });

  test('leaves a device that was running as it was', () async {
    _devices.writeAsStringSync('${_ownDevice('Booted')}\n');
    final run = await _simulator();
    expect(await run.firstLine, 'ready $_udid', reason: run.stderr);

    await run.process.stdin.close();

    expect(await run.process.exitCode, 0, reason: run.stderr);
    expect(_recordedCalls, ['boot $_udid']);
    expect(_devices.readAsLinesSync(), [_ownDevice('Booted')]);
  });

  test('never uses a device a live device session claimed', () async {
    _devices.writeAsStringSync('${_ownDevice('Shutdown')}\n');
    Directory('${_home.path}/agent-device/device-claims')
        .createSync(recursive: true);
    File('${_home.path}/agent-device/device-claims/t3.json').writeAsStringSync(
      jsonEncode({
        'device': {'id': _udid},
        'ownerPid': pid,
      }),
    );
    final run = await _simulator();

    expect(await run.firstLine, isNull);
    expect(await run.process.exitCode, 75, reason: run.stderr);
    expect(_recordedCalls, isEmpty);
  });
}
