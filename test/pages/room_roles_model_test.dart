import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_power_levels.dart';
import 'package:meteor/pages/room_roles/room_roles_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

const _roomId = '!room:localhost';

enum _Group { roles, messages }

Map<String, Object?> _settings({int sendLevel = 0}) => {
  'thresholds': [
    for (final action in PowerLevelAction.values)
      {
        'action': action.name,
        'level': action == PowerLevelAction.sendMessages ? sendLevel : 50,
        'canChange': true,
      },
  ],
  'ownLevel': 100,
  'canChange': true,
  'usersDefault': 0,
};

Map<String, Object?> _members(List<String> names) => {
  'members': [
    for (final name in names)
      {
        'userId': '@$name:localhost',
        'displayName': name,
        'avatarUrl': null,
        'membership': 'joined',
        'role': 'moderator',
        'isCurrentUser': false,
        'powerLevel': 50,
        'canKick': false,
        'canBan': false,
        'canUnban': false,
        'canChangePowerLevel': true,
        'verification': 'unknown',
      },
  ],
  'canChangePowerLevels': true,
  'maxGrantablePowerLevel': 100,
  'defaultPowerLevel': 0,
  'canNotifyRoom': false,
};

void main() {
  late FakeNative native;
  late RoomRolesModel<_Group> model;

  RoomRolesModel<_Group> open() => model = RoomRolesModel(
    const AccountHub(null),
    const AccountEvents(null),
    _roomId,
  );

  int? sendLevel() => model.settings?.levelOf(PowerLevelAction.sendMessages);

  List<String> names() => [
    for (final member in model.members?.members ?? const []) member.displayName,
  ];

  int reads() => native.argsOf('room_power_level_settings').length;

  setUp(() {
    native = FakeNative(
      responses: {
        'room_power_level_settings': _settings(),
        'room_members': _members(['Ada']),
        'set_room_power_level_threshold': null,
        'set_room_member_power_level': null,
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('reads the settings and the members as it opens', () async {
    open();
    expect(model.isLoading, isTrue);
    expect(model.settings, isNull);
    await pumpEventQueue();

    expect(model.isLoading, isFalse);
    expect(sendLevel(), 0);
    expect(names(), ['Ada']);
    expect(model.loadError, isNull);
    expect(model.membersError, isNull);
  });

  test('a read that failed keeps what it has, each half on its own', () async {
    open();
    await pumpEventQueue();
    native.responses['room_power_level_settings'] = commandFailure(
      'offline',
      'network',
    );
    native.responses['room_members'] = _members(['Ada', 'Mo']);

    await model.load();

    expect(sendLevel(), 0);
    expect(model.loadError?.code, HubErrorCode.network);
    expect(names(), ['Ada', 'Mo']);
    expect(model.membersError, isNull);

    native.responses['room_power_level_settings'] = _settings(sendLevel: 50);
    native.responses['room_members'] = commandFailure('no', 'forbidden');
    await model.load();

    expect(sendLevel(), 50);
    expect(model.loadError, isNull);
    expect(names(), ['Ada', 'Mo']);
    expect(model.membersError?.code, HubErrorCode.forbidden);
  });

  test('a first read that failed has nothing and says why', () async {
    native.responses['room_power_level_settings'] = commandFailure(
      'offline',
      'network',
    );
    open();
    await pumpEventQueue();

    expect(model.settings, isNull);
    expect(model.isLoading, isFalse);
    expect(model.loadError?.code, HubErrorCode.network);
    expect(names(), ['Ada']);
  });

  test('reads again when sync changes its room, and no other', () async {
    open();
    await pumpEventQueue();
    final before = reads();

    native.emit('room_details_changed', '!other:localhost');
    await pumpEventQueue();
    expect(reads(), before);

    native.responses['room_members'] = _members(['Ada', 'Mo']);
    native.emit('room_details_changed', _roomId);
    await pumpEventQueue();
    expect(reads(), before + 1);
    expect(names(), ['Ada', 'Mo']);
  });

  test('an older read answering last does not replace a newer one', () async {
    open();
    await pumpEventQueue();
    final older = native.gates['room_members'] = Completer<void>();
    final first = model.load();
    await pumpEventQueue();
    native
      ..gates.remove('room_members')
      ..responses['room_members'] = _members(['Newer']);
    await model.load();
    expect(names(), ['Newer']);

    native.responses['room_members'] = _members(['Older']);
    older.complete();
    await first;

    expect(names(), ['Newer']);
  });

  test('a threshold shows what was asked while it is saved, takes no other '
      'meanwhile, and reads anew once saved', () async {
    open();
    await pumpEventQueue();
    final before = reads();
    final saved = native.gates['set_room_power_level_threshold'] =
        Completer<void>();

    final saving = model.setThreshold(
      _Group.messages,
      'Sending',
      PowerLevelAction.sendMessages,
      50,
    );
    await model.setThreshold(
      _Group.messages,
      'Sending',
      PowerLevelAction.sendMessages,
      100,
    );
    await pumpEventQueue();
    expect(model.pendingLevelOf(PowerLevelAction.sendMessages), 50);
    expect(model.pendingLevelOf(PowerLevelAction.invite), isNull);

    native.responses['room_power_level_settings'] = _settings(sendLevel: 50);
    saved.complete();
    await saving;

    expect(native.argsOf('set_room_power_level_threshold'), hasLength(1));
    expect(model.pendingLevelOf(PowerLevelAction.sendMessages), isNull);
    expect(reads(), before + 1);
    expect(sendLevel(), 50);
    expect(model.failureOf(_Group.messages), isNull);
  });

  test('a change that failed says why under its group until the next '
      'change of that group, and reads nothing', () async {
    native.responses['set_room_power_level_threshold'] = commandFailure(
      'no',
      'forbidden',
    );
    open();
    await pumpEventQueue();
    final before = reads();

    await model.setThreshold(
      _Group.messages,
      'Sending',
      PowerLevelAction.sendMessages,
      50,
    );

    expect(model.failureOf(_Group.messages)?.action, 'Sending');
    expect(
      model.failureOf(_Group.messages)?.error.code,
      HubErrorCode.forbidden,
    );
    expect(model.failureOf(_Group.roles), isNull);
    expect(model.pendingLevelOf(PowerLevelAction.sendMessages), isNull);
    expect(reads(), before);

    native.responses['set_room_power_level_threshold'] = null;
    await model.setThreshold(
      _Group.messages,
      'Sending',
      PowerLevelAction.sendMessages,
      50,
    );
    expect(model.failureOf(_Group.messages), isNull);
  });

  test('a change the end of the session cut short explains nothing', () async {
    native.responses['set_room_member_power_level'] = commandFailure(
      'gone',
      'sessionEnded',
    );
    open();
    await pumpEventQueue();

    await model.setMemberLevel(_Group.roles, 'Removing', '@Ada:localhost', 0);

    expect(model.failureOf(_Group.roles), isNull);
  });

  test('a member is busy while their role changes, once at a time', () async {
    open();
    await pumpEventQueue();
    final saved = native.gates['set_room_member_power_level'] =
        Completer<void>();

    final saving = model.setMemberLevel(
      _Group.roles,
      'Removing',
      '@Ada:localhost',
      0,
    );
    unawaited(
      model.setMemberLevel(_Group.roles, 'Removing', '@Ada:localhost', 0),
    );
    await pumpEventQueue();
    expect(model.savingMembers.keys, {'@Ada:localhost'});
    saved.complete();
    await saving;

    expect(native.argsOf('set_room_member_power_level'), hasLength(1));
    expect(model.savingMembers.isEmpty, isTrue);
  });

  test(
    'what ends once the page is gone reads nothing and tells nobody',
    () async {
      open();
      await pumpEventQueue();
      final saved = native.gates['set_room_power_level_threshold'] =
          Completer<void>();
      final saving = model.setThreshold(
        _Group.messages,
        'Sending',
        PowerLevelAction.sendMessages,
        50,
      );
      await pumpEventQueue();
      final before = reads();
      var notifications = 0;
      model.addListener(() => notifications++);
      model.dispose();

      saved.complete();
      await saving;
      native.emit('room_details_changed', _roomId);
      await pumpEventQueue();

      expect(reads(), before);
      expect(notifications, 0);
      open();
    },
  );
}
