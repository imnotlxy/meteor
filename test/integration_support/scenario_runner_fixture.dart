// Scenario files for scenario_runner_test.dart, run by plain `dart` as the
// end-to-end app runs them, one per process.

import 'dart:async';

import 'package:test_api/scaffolding.dart';

import '../../integration_test/support/scenario_runner.dart';

Future<void> main(List<String> arguments) => runScenario(arguments, {
  'passes': () => test('passes', () {}),
  'body fails': () => test('fails', () => throw StateError('body')),
  'tear-down fails': () {
    test('passes', () {});
    tearDownAll(() => throw StateError('tear-down'));
  },
  'error after its test, during the next one': () {
    final gate = Completer<void>();
    test('leaves work behind', () {
      unawaited(gate.future.then((_) => throw StateError('late')));
    });
    test('lets it fail', () async {
      gate.complete();
      await Future<void>(() {});
    });
  },
  'error after its test, during tearDownAll': () {
    final gate = Completer<void>();
    test('leaves work behind', () {
      unawaited(gate.future.then((_) => throw StateError('late')));
    });
    tearDownAll(() async {
      gate.complete();
      await Future<void>(() {});
    });
  },
  'only set-up and tear-down': () {
    setUpAll(() {});
    tearDownAll(() {});
  },
  'only skipped tests': () {
    test('skipped', () {}, skip: true);
    test('skips itself', () => markTestSkipped('skipped'));
    tearDownAll(() {});
  },
  'no tests': () {},
  'skipped here': () => skipHere('not on this platform'),
  'skipped here, failing in tear-down': () {
    skipHere('not on this platform');
    tearDownAll(() => throw StateError('tear-down'));
  },
});
