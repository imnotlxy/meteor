// The end-to-end app runs scenarios with its own runner, so its verdict is
// checked here on plain Dart scenarios, each in a process of its own.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _fixture = 'test/integration_support/scenario_runner_fixture.dart';

String get _dart {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  return flutterRoot == null ? 'dart' : '$flutterRoot/bin/dart';
}

Future<ProcessResult> _run(String scenario) => Process.run(
  _dart,
  ['run', _fixture],
  environment: {'METEOR_E2E_SCENARIO': scenario},
);

Future<int> _exitCode(String scenario) async => (await _run(scenario)).exitCode;

void main() {
  test('passes a scenario whose tests all pass', () async {
    expect(await _exitCode('passes'), 0);
  });

  test('passes a scenario that skips itself on this platform', () async {
    final result = await _run('skipped here');
    expect(result.exitCode, 0);
    expect(result.stdout, contains('skipped on '));
  });

  for (final scenario in [
    'error after its test, during the next one',
    'error after its test, during tearDownAll',
  ]) {
    test('fails a scenario with an $scenario', () async {
      final result = await _run(scenario);
      expect(result.exitCode, 1);
      expect(
        result.stdout,
        contains('error in leaves work behind:\nBad state: late'),
      );
    });
  }

  for (final scenario in [
    'body fails',
    'tear-down fails',
    'only set-up and tear-down',
    'only skipped tests',
    'no tests',
    'skipped here, failing in tear-down',
  ]) {
    test('fails a scenario: $scenario', () async {
      expect(await _exitCode(scenario), 1);
    });
  }

  test('refuses an unknown scenario', () async {
    expect(await _exitCode('unknown'), 2);
  });
}
