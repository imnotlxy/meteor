import 'dart:async';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/call/camera_portal.dart';
import 'package:meteor/services/call/camera_question_exit.dart';

class _Portal implements CameraPortal {
  Completer<void>? question;

  @override
  Future<void>? get questionAnswered => question?.future;

  @override
  CameraRequest? ask() => null;

  @override
  Stream<void> get changes => const Stream.empty();
}

void main() {
  late _Portal portal;
  late int hidden;
  late CameraQuestionExit exit;

  setUp(() {
    portal = _Portal();
    hidden = 0;
    exit = CameraQuestionExit(portal: portal, hideWindow: () async => hidden++);
  });

  Future<bool?> settled(Future<bool> mayExit) async {
    bool? result;
    unawaited(mayExit.then((value) => result = value));
    await pumpEventQueue();
    return result;
  }

  test('quits at once without a portal, or a question', () async {
    expect(
      await CameraQuestionExit(hideWindow: () async => hidden++).mayExit(),
      isTrue,
    );
    expect(await exit.mayExit(), isTrue);
    expect(hidden, 0);
  });

  test(
    'hides the window and quits only when the question is answered',
    () async {
      portal.question = Completer();
      final mayExit = exit.mayExit();
      expect(await settled(mayExit), isNull);
      expect(hidden, 1);
      exit.lifecycleChanged(AppLifecycleState.hidden);
      expect(await settled(mayExit), isNull);

      portal.question!.complete();
      expect(await mayExit, isTrue);
    },
  );

  test('does not quit under a window the user brought back', () async {
    portal.question = Completer();
    final mayExit = exit.mayExit();
    exit
      ..lifecycleChanged(AppLifecycleState.hidden)
      ..lifecycleChanged(AppLifecycleState.inactive);

    expect(await mayExit, isFalse);
    portal.question!.complete();
    expect(await exit.mayExit(), isTrue);
  });

  test('takes what the window told before it was hidden for nothing', () async {
    portal.question = Completer();
    final mayExit = exit.mayExit();
    exit
      ..lifecycleChanged(AppLifecycleState.inactive)
      ..lifecycleChanged(AppLifecycleState.resumed);

    expect(await settled(mayExit), isNull);
    portal.question!.complete();
    expect(await mayExit, isTrue);
  });
}
