import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/pages/room_security/room_security_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

const _roomId = '!room:localhost';

Map<String, Object?> _settings({
  String joinRule = 'invite',
  String history = 'shared',
  bool isPublished = false,
}) => {
  'joinRule': joinRule,
  'allowedSpaceIds': <String>[],
  'supportsRestricted': true,
  'historyVisibility': history,
  'isEncrypted': false,
  'isPublishedInDirectory': isPublished,
  'canonicalAlias': null,
  'altAliases': <String>[],
  'localAliases': <String>[],
  'aliasServerName': 'localhost',
  'joinedSpaces': <Object>[],
  'permissions': {
    'canChangeJoinRule': true,
    'canChangeHistoryVisibility': true,
    'canEnableEncryption': true,
    'canChangeMainAddress': true,
  },
};

void main() {
  late FakeNative native;
  late RoomSecurityModel model;

  RoomSecurityModel open() => model = RoomSecurityModel(
    const AccountHub(null),
    const AccountEvents(null),
    _roomId,
  );

  int reads() => native.argsOf('room_security_settings').length;

  setUp(() {
    native = FakeNative(
      responses: {
        'room_security_settings': _settings(),
        'set_room_join_rule': null,
        'set_room_history_visibility': null,
        'set_room_directory_visibility': null,
        'enable_room_encryption': null,
        'set_room_canonical_alias': null,
        'remove_room_alias': null,
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('reads the settings as it opens, and again when sync changes its '
      'room', () async {
    open();
    expect(model.settings.isLoading, isTrue);
    await pumpEventQueue();
    expect(model.settings.value?.joinRule, RoomJoinRule.invite);

    native.emit('room_details_changed', '!other:localhost');
    await pumpEventQueue();
    expect(reads(), 1);

    native.responses['room_security_settings'] = _settings(joinRule: 'public');
    native.emit('room_details_changed', _roomId);
    await pumpEventQueue();
    expect(reads(), 2);
    expect(model.settings.value?.joinRule, RoomJoinRule.public);
  });

  test('a read that failed keeps the settings it has', () async {
    open();
    await pumpEventQueue();
    native.responses['room_security_settings'] = commandFailure(
      'no',
      'network',
    );

    await model.settings.load();

    expect(model.settings.value?.joinRule, RoomJoinRule.invite);
    expect(model.settings.error?.code, HubErrorCode.network);
  });

  test('a change shows what was asked while it is saved, takes no other of '
      'its group, and is saving until the settings are read anew', () async {
    open();
    await pumpEventQueue();
    final saved = native.gates['set_room_join_rule'] = Completer<void>();

    final changing = model.changeJoinRule(
      RoomJoinRule.public,
      allowedSpaceIds: const [],
      failedAction: 'Access',
    );
    await model.changeJoinRule(
      RoomJoinRule.knock,
      allowedSpaceIds: const [],
      failedAction: 'Access',
    );
    await pumpEventQueue();
    expect(model.pendingJoinRule, RoomJoinRule.public);
    expect(model.saving.contains(RoomSecurityGroup.access), isTrue);
    expect(model.saving.contains(RoomSecurityGroup.history), isFalse);

    native.responses['room_security_settings'] = _settings(joinRule: 'public');
    final read = native.gates['room_security_settings'] = Completer<void>();
    saved.complete();
    await pumpEventQueue();
    expect(model.saving.contains(RoomSecurityGroup.access), isTrue);
    read.complete();
    await changing;

    expect(native.argsOf('set_room_join_rule'), hasLength(1));
    expect(model.saving.isEmpty, isTrue);
    expect(model.pendingJoinRule, isNull);
    expect(model.settings.value?.joinRule, RoomJoinRule.public);
  });

  test('groups save side by side', () async {
    open();
    await pumpEventQueue();
    final history = native.gates['set_room_history_visibility'] =
        Completer<void>();

    final changing = model.changeHistoryVisibility(
      RoomHistoryVisibility.joined,
      failedAction: 'History',
    );
    await model.setPublished(true, failedAction: 'Directory');
    expect(model.pendingHistoryVisibility, RoomHistoryVisibility.joined);
    expect(model.pendingPublished, isNull);
    expect(native.argsOf('set_room_directory_visibility'), hasLength(1));
    history.complete();
    await changing;
    expect(model.pendingHistoryVisibility, isNull);
  });

  test('a change that failed says why under its group until the next '
      'change of it, and reads nothing', () async {
    native.responses['enable_room_encryption'] = commandFailure(
      'no',
      'forbidden',
    );
    open();
    await pumpEventQueue();

    await model.enableEncryption(failedAction: 'Encryption');

    expect(model.failureOf(RoomSecurityGroup.encryption), (
      action: 'Encryption',
      code: HubErrorCode.forbidden,
    ));
    expect(model.failureOf(RoomSecurityGroup.access), isNull);
    expect(reads(), 1);

    native.responses['enable_room_encryption'] = null;
    await model.enableEncryption(failedAction: 'Encryption');
    expect(model.failureOf(RoomSecurityGroup.encryption), isNull);
    expect(reads(), 2);
  });

  test('a change the end of the session cut short explains nothing', () async {
    native.responses['remove_room_alias'] = commandFailure(
      'gone',
      'sessionEnded',
    );
    open();
    await pumpEventQueue();

    await model.removeAddress('#a:localhost', failedAction: 'Remove');

    expect(model.failureOf(RoomSecurityGroup.addresses), isNull);
  });

  test('an address added that could not become the main one says so, and '
      'the settings are read anew either way', () async {
    open();
    await pumpEventQueue();

    model.addressAdded(
      notMainAction: 'Added, not main',
      mainAddressError: HubErrorCode.forbidden,
    );
    await pumpEventQueue();
    expect(model.failureOf(RoomSecurityGroup.addresses), (
      action: 'Added, not main',
      code: HubErrorCode.forbidden,
    ));
    expect(reads(), 2);

    model.addressAdded(
      notMainAction: 'Added, not main',
      mainAddressError: null,
    );
    await pumpEventQueue();
    expect(model.failureOf(RoomSecurityGroup.addresses), isNull);
    expect(reads(), 3);
  });

  test(
    'making an address the main one and removing one name the address',
    () async {
      open();
      await pumpEventQueue();

      await model.makeMainAddress('#a:localhost', failedAction: 'Main');
      await model.removeAddress('#b:localhost', failedAction: 'Remove');

      expect(
        native.argsOf('set_room_canonical_alias').single['alias'],
        '#a:localhost',
      );
      expect(
        native.argsOf('remove_room_alias').single['alias'],
        '#b:localhost',
      );
    },
  );

  test(
    'what ends once the page is gone reads nothing and tells nobody',
    () async {
      open();
      await pumpEventQueue();
      final saved = native.gates['set_room_directory_visibility'] =
          Completer<void>();
      final changing = model.setPublished(true, failedAction: 'Directory');
      await pumpEventQueue();
      var notifications = 0;
      model.addListener(() => notifications++);
      model.dispose();

      saved.complete();
      await changing;
      await pumpEventQueue();

      expect(reads(), 1);
      expect(notifications, 0);
      open();
    },
  );
}
