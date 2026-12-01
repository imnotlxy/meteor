import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

enum _Report { saved, saveFailed }

/// A page's worth of each primitive, with the answers held by the test.
class _Model extends PageModel<_Report> {
  final List<Completer<int>> asked = [];

  late final Loaded<int> number = loaded(() {
    final answer = Completer<int>();
    asked.add(answer);
    return answer.future;
  });

  late final PendingChanges<String> saving = pendingChanges();

  void followNumbers(Stream<int> numbers) => follow(numbers, number.take);

  void setLabel(String value) => update(() => label = value);
  String label = '';

  Future<ChangeOutcome<void>> save(String key, Future<void> answer) async {
    final outcome = await saving.run(key, () => answer);
    if (outcome.isDone) report(_Report.saved);
    if (outcome.error case final error?) report(_Report.saveFailed, error);
    return outcome;
  }
}

/// Counts what its loads brought that counted.
class _Counting extends PageModel<Never> {
  final List<Completer<int>> asked = [];
  final List<int> taken = [];

  late final Loaded<int> number = loaded(() {
    final answer = Completer<int>();
    asked.add(answer);
    return answer.future;
  }, onLoaded: taken.add);
}

const _refused = HubException('refused', code: HubErrorCode.forbidden);

void main() {
  late _Model model;
  late int notifications;
  late List<(_Report, HubException?)> reports;

  setUp(() {
    notifications = 0;
    reports = [];
    model = _Model()
      ..addListener(() => notifications++)
      ..onReport = (report, error) => reports.add((report, error));
  });

  group('what is loaded', () {
    test('is nothing until asked for, then loading, then the value', () async {
      expect(model.number.hasValue, isFalse);
      expect(model.number.isLoading, isFalse);

      final loading = model.number.load();
      expect(model.number.isLoading, isTrue);
      expect(notifications, 1);
      model.asked.single.complete(7);

      expect(await loading, isTrue);
      expect(model.number.value, 7);
      expect(model.number.hasValue, isTrue);
      expect(model.number.isLoading, isFalse);
      expect(model.number.error, isNull);
      expect(notifications, 2);
    });

    test('keeps its value while it is loaded again and when that fails, '
        'and the failure until the next answer', () async {
      final first = model.number.load();
      model.asked[0].complete(7);
      await first;

      final second = model.number.load();
      expect(model.number.value, 7);
      expect(model.number.isLoading, isTrue);
      model.asked[1].completeError(_refused);
      expect(await second, isTrue);
      expect(model.number.value, 7);
      expect(model.number.error, same(_refused));
      expect(model.number.isLoading, isFalse);

      final third = model.number.load();
      expect(model.number.error, same(_refused));
      model.asked[2].complete(8);
      await third;
      expect(model.number.value, 8);
      expect(model.number.error, isNull);
    });

    test('takes only the answer of the load started last', () async {
      final older = model.number.load();
      final newer = model.number.load();

      model.asked[1].complete(2);
      expect(await newer, isTrue);
      model.asked[0].complete(1);
      expect(await older, isFalse);

      expect(model.number.value, 2);
      expect(model.number.isLoading, isFalse);
    });

    test('does not let an older failure hide a newer value', () async {
      final older = model.number.load();
      final newer = model.number.load();
      model.asked[1].complete(2);
      await newer;
      model.asked[0].completeError(_refused);
      await older;

      expect(model.number.value, 2);
      expect(model.number.error, isNull);
    });

    test(
      'stays loading while an older answer comes before the newer one',
      () async {
        final older = model.number.load();
        final newer = model.number.load();
        model.asked[0].complete(1);
        await older;

        expect(model.number.isLoading, isTrue);
        expect(model.number.hasValue, isFalse);
        model.asked[1].complete(2);
        await newer;
        expect(model.number.isLoading, isFalse);
      },
    );

    test('takes a value from an event over a load on its way', () async {
      final numbers = StreamController<int>(sync: true);
      addTearDown(numbers.close);
      model.followNumbers(numbers.stream);
      final loading = model.number.load();

      numbers.add(9);
      expect(model.number.value, 9);
      expect(model.number.isLoading, isFalse);
      model.asked.single.complete(1);

      expect(await loading, isFalse);
      expect(model.number.value, 9);
    });

    test('a value taken clears the failure of the load before', () async {
      final loading = model.number.load();
      model.asked.single.completeError(_refused);
      await loading;

      model.number.take(3);

      expect(model.number.error, isNull);
      expect(model.number.value, 3);
    });

    test('drops a load that was invalidated, and stops showing it', () async {
      final loading = model.number.load();
      model.number.invalidate();
      expect(model.number.isLoading, isFalse);
      model.asked.single.complete(1);

      expect(await loading, isFalse);
      expect(model.number.hasValue, isFalse);
    });

    test('lets a failure that is no HubException through', () async {
      final loading = model.number.load();
      model.asked.single.completeError(StateError('a bug'));

      await expectLater(loading, throwsStateError);
    });
  });

  group('changes under way', () {
    test('are pending until they end, and tell how they ended', () async {
      final answer = Completer<void>();
      final saving = model.save('a', answer.future);
      expect(model.saving.contains('a'), isTrue);
      expect(model.saving.contains('b'), isFalse);
      expect(notifications, 1);

      answer.complete();
      final outcome = await saving;

      expect(outcome.isDone, isTrue);
      expect(outcome.wasDropped, isFalse);
      expect(model.saving.isEmpty, isTrue);
      expect(reports, [(_Report.saved, null)]);
      expect(notifications, 2);
    });

    test('run once for the same thing, however often asked', () async {
      final answer = Completer<void>();
      var runs = 0;
      Future<ChangeOutcome<void>> tap() => model.saving.run('a', () {
        runs++;
        return answer.future;
      });
      final first = tap();
      final second = await tap();

      expect(second.wasDropped, isTrue);
      expect(runs, 1);
      answer.complete();
      expect((await first).isDone, isTrue);

      expect((await tap()).isDone, isTrue);
      expect(runs, 2);
    });

    test('of different things run side by side', () async {
      final a = Completer<void>();
      final b = Completer<void>();
      final savingA = model.save('a', a.future);
      final savingB = model.save('b', b.future);
      expect(model.saving.contains('a'), isTrue);
      expect(model.saving.contains('b'), isTrue);

      b.complete();
      await savingB;
      expect(model.saving.contains('a'), isTrue);
      expect(model.saving.contains('b'), isFalse);
      a.complete();
      await savingA;
    });

    test('report their failure with the error', () async {
      final outcome = await model.save('a', Future.error(_refused));

      expect(outcome.isDone, isFalse);
      expect(outcome.error, same(_refused));
      expect(model.saving.isEmpty, isTrue);
      expect(reports, [(_Report.saveFailed, _refused)]);
    });

    test('hand on what the change answered with', () async {
      final outcome = await model.saving.run('a', () async => 42);

      expect(outcome.value, 42);
    });
  });

  group('an answer the end of the session cut short', () {
    const sessionOver = HubException('over', code: HubErrorCode.sessionEnded);

    test('is no failure of a change, and reaches nobody', () async {
      final outcome = await model.save('a', Future.error(sessionOver));

      expect(outcome.wasDropped, isTrue);
      expect(outcome.sessionEnded, isTrue);
      expect(outcome.isDone, isFalse);
      expect(outcome.error, isNull);
      expect(reports, isEmpty);
      expect(model.saving.isEmpty, isTrue);
    });

    test('is told apart from a change that did not run', () async {
      final saved = Completer<void>();
      final first = model.save('a', saved.future);
      final second = await model.save('a', Future.value());
      saved.complete();

      expect(second.wasDropped, isTrue);
      expect(second.sessionEnded, isFalse);
      expect((await first).sessionEnded, isFalse);
    });

    test('is no failure of a load, which leaves what was loaded and what '
        'failed before as they were', () async {
      final first = model.number.load();
      model.asked.single.complete(7);
      await first;

      final again = model.number.load();
      model.asked.last.completeError(sessionOver);

      expect(await again, isFalse);
      expect(model.number.value, 7);
      expect(model.number.error, isNull);
    });
  });

  test('what a load brings changes anything else only once it is taken', () {
    final model = _Counting();
    final early = model.number.load();
    final late = model.number.load();

    model.asked[1].complete(2);
    model.asked[0].complete(1);

    return Future.wait([early, late]).then((_) {
      expect(model.number.value, 2);
      expect(model.taken, [2]);
      model.number.take(3);
      expect(model.taken, [2], reason: 'only what a load brought');
    });
  });

  group('once disposed', () {
    test('an answer on its way changes nothing and reaches nobody', () async {
      final loading = model.number.load();
      final saved = Completer<void>();
      final saving = model.save('a', saved.future);
      final before = notifications;
      model.dispose();

      model.asked.single.complete(1);
      saved.complete();

      expect(await loading, isFalse);
      expect((await saving).wasDropped, isTrue);
      expect(model.number.hasValue, isFalse);
      expect(notifications, before);
      expect(reports, isEmpty);
    });

    test('nothing is asked or changed any more', () async {
      model.dispose();

      expect(await model.number.load(), isFalse);
      expect(model.asked, isEmpty);
      var ran = false;
      final outcome = await model.saving.run('a', () async => ran = true);
      expect(outcome.wasDropped, isTrue);
      expect(ran, isFalse);
      model.number.take(1);
      expect(model.number.hasValue, isFalse);
      model.setLabel('late');
      expect(model.label, '');
    });

    test('events are no longer followed', () async {
      var listeners = 0;
      final numbers = StreamController<int>(
        sync: true,
        onListen: () => listeners++,
        onCancel: () => listeners--,
      );
      addTearDown(numbers.close);
      model.followNumbers(numbers.stream);
      expect(listeners, 1);

      model.dispose();

      expect(listeners, 0);
    });
  });

  test('an update tells the listeners once', () {
    model.setLabel('shown');

    expect(model.label, 'shown');
    expect(notifications, 1);
  });
}
