import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/room_upgrade_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

void main() {
  late FakeNative native;
  late RoomUpgradeModel model;
  late List<RoomUpgradeEnd> ends;

  RoomUpgradeModel open() {
    ends = [];
    return model = RoomUpgradeModel(const AccountHub(null), '!old:x')
      ..onReport = (end, _) => ends.add(end);
  }

  setUp(() {
    native = FakeNative(
      responses: {'upgrade_room': '!new:x'},
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    open();
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test(
    'upgrades once however often asked, and ends with the new room',
    () async {
      final answer = native.gates['upgrade_room'] = Completer<void>();

      final upgrading = model.upgrade();
      unawaited(model.upgrade());
      expect(model.isUpgrading, isTrue);
      answer.complete();
      await upgrading;

      expect(native.argsOf('upgrade_room'), [
        {'roomId': '!old:x'},
      ]);
      expect(ends, [(replacementRoomId: '!new:x')]);
      // Busy until the dialog has closed.
      expect(model.isUpgrading, isTrue);
      expect(model.failure, isNull);
    },
  );

  test(
    'a failure is kept to explain, and the upgrade can be tried again',
    () async {
      native.responses['upgrade_room'] = commandFailure('no', 'forbidden');

      await model.upgrade();

      expect(model.isUpgrading, isFalse);
      expect(model.failure?.code, HubErrorCode.forbidden);
      expect(ends, isEmpty);

      native.responses['upgrade_room'] = '!new:x';
      final again = model.upgrade();
      expect(model.failure, isNull);
      await again;
      expect(ends, [(replacementRoomId: '!new:x')]);
    },
  );

  test('the end of the session ends it with no room and no failure', () async {
    native.responses['upgrade_room'] = commandFailure('gone', 'sessionEnded');

    await model.upgrade();

    expect(ends, [(replacementRoomId: null)]);
    expect(model.failure, isNull);
    expect(model.isUpgrading, isTrue);
  });

  test('an answer that comes once the dialog is gone ends nothing', () async {
    final answer = native.gates['upgrade_room'] = Completer<void>();
    final upgrading = model.upgrade();
    model.dispose();

    answer.complete();
    await upgrading;

    expect(ends, isEmpty);
    open();
  });
}
