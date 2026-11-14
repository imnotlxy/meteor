import 'dart:async';
import 'dart:io';

// The runner of `flutter test` lives in the Flutter tool, which would build
// the app anew for every scenario file; flutter_test runs tests without it
// from these same classes.
import 'package:test_api/src/backend/declarer.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/group.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/invoker.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/live_test.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/runtime.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/state.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/suite.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/suite_platform.dart'; // ignore: implementation_imports
import 'package:test_api/src/backend/test.dart'; // ignore: implementation_imports

/// The entry point of the app `tool/e2e/run.sh` builds once for all
/// scenarios: runs the scenario file whose name `METEOR_E2E_SCENARIO` gives,
/// out of [scenarios] by name, and ends the process with 0 only if it ran at
/// least one test and every test passed, set-ups and tear-downs included, or
/// the scenario called [skipHere].
Future<void> runScenario(Map<String, void Function()> scenarios) async {
  final name = Platform.environment['METEOR_E2E_SCENARIO'];
  final scenarioMain = scenarios[name];
  if (scenarioMain == null) {
    stderr.writeln('no scenario "$name"; run scenarios with `just e2e`');
    exit(2);
  }
  // Errors a test leaves behind go to that test, as with `flutter test`;
  // only those of no test end the process at once.
  final passed = await runZonedGuarded(
    () => Invoker.guard(() async {
      final declarer = Declarer()..declare(scenarioMain);
      final group = declarer.build();
      final run = _SuiteRun(Suite(group, SuitePlatform(Runtime.vm)));
      await run.group(group, []);
      return run.finish(name!);
    }),
    (error, stack) {
      stdout.writeln('uncaught error:\n$error\n$stack');
      exit(1);
    },
  );
  await stdout.flush();
  exit(passed == true ? 0 : 1);
}

String? _skippedHere;

/// Declares that the scenario checks nothing on this platform, for [reason],
/// so that it passes without a test. Any other skip still fails it, as it
/// would leave the scenario unchecked everywhere.
void skipHere(String reason) {
  _skippedHere = reason;
  // The runners list this line.
  stdout.writeln('skipped on ${Platform.operatingSystem}: $reason');
}

/// Runs the tests of a suite in the order `flutter test` does and keeps
/// listening to every one of them until the end, as an error a test leaves
/// behind may only arrive while a later one runs and still fails it.
class _SuiteRun {
  _SuiteRun(this.suite);

  final Suite suite;
  final _liveTests = <LiveTest>[];
  final _subscriptions = <StreamSubscription<Object>>[];
  var _testBodiesRun = 0;

  bool get _anyFailed =>
      _liveTests.any((liveTest) => !liveTest.state.result.isPassing);

  Future<void> group(Group group, List<Group> parents) async {
    parents = [...parents, group];
    if (group.metadata.skip) {
      return;
    }
    if (group.setUpAll case final setUpAll?) {
      await _run(setUpAll, parents);
    }
    if (!_anyFailed) {
      for (final entry in group.entries) {
        if (entry is Group) {
          await this.group(entry, parents);
        } else if (!entry.metadata.skip) {
          final liveTest = await _run(entry as Test, parents);
          if (liveTest.state.result != Result.skipped) {
            _testBodiesRun++;
          }
        }
      }
    }
    if (group.tearDownAll case final tearDownAll?) {
      await _run(tearDownAll, parents);
    }
  }

  Future<LiveTest> _run(Test test, List<Group> parents) async {
    final liveTest = test.load(suite, groups: parents);
    _liveTests.add(liveTest);
    final testName = liveTest.test.name;
    stdout.writeln('== $testName');
    // A test's prints arrive as messages, and its errors only as events.
    _subscriptions
      ..add(liveTest.onMessage.listen((m) => stdout.writeln(m.text)))
      ..add(
        liveTest.onError.listen(
          (error) => stdout.writeln(
            'error in $testName:\n${error.error}\n${error.stackTrace}',
          ),
        ),
      );
    await liveTest.run();
    stdout.writeln(
      liveTest.state.result.isPassing ? 'passed' : 'FAILED: $testName',
    );
    return liveTest;
  }

  Future<bool> finish(String scenario) async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    final failed = [
      for (final liveTest in _liveTests)
        if (!liveTest.state.result.isPassing) liveTest.test.name,
    ];
    if (failed.isNotEmpty) {
      stdout.writeln('failed: ${failed.join(', ')}');
    }
    if (_skippedHere != null) {
      return failed.isEmpty;
    }
    if (_testBodiesRun == 0) {
      stdout.writeln('$scenario ran no test');
    }
    return failed.isEmpty && _testBodiesRun > 0;
  }
}
