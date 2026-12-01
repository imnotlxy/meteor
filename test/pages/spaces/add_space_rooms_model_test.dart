import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/spaces/add_space_rooms_model.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/builders.dart';
import '../../support/fake_native.dart';

const _space = '!space:x';

void main() {
  late FakeNative native;
  late AddSpaceRoomsModel model;
  late List<(AddSpaceRoomsReport, HubException?)> reports;

  AddSpaceRoomsModel open() {
    reports = [];
    return model = AddSpaceRoomsModel(
      const AccountHub(null),
      spaceId: _space,
      existingChildIds: {'!child:x'},
    )..onReport = (report, error) => reports.add((report, error));
  }

  List<String> shown() => [
    for (final room in model.visibleCandidates) room.name,
  ];

  setUp(() {
    native = FakeNative(
      rooms: [
        roomJson(id: _space, name: 'The space', isSpace: true),
        roomJson(id: '!child:x', name: 'Already there'),
        roomJson(id: '!dm:x', name: 'Direct', isDirect: true),
        roomJson(id: '!invite:x', name: 'Invited', isInvited: true),
        roomJson(id: '!zoo:x', name: 'Zoo'),
        roomJson(id: '!sub:x', name: 'Annex', isSpace: true),
        roomJson(id: '!lab:x', name: 'lab'),
      ],
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    open();
  });
  tearDown(() {
    model.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('offers the joined rooms that can be added, rooms before spaces', () {
    expect(shown(), ['lab', 'Zoo', 'Annex']);
  });

  test('narrows the candidates by name', () {
    model.query = ' zO ';
    expect(shown(), ['Zoo']);
    model.query = '';
    expect(shown(), hasLength(3));
  });

  test('chooses and unchooses rooms', () {
    model
      ..toggle('!zoo:x')
      ..toggle('!lab:x')
      ..toggle('!zoo:x');

    expect(model.isSelected('!lab:x'), isTrue);
    expect(model.isSelected('!zoo:x'), isFalse);
    expect(model.selectedCount, 1);
  });

  test('adds the chosen rooms once, and reports that it is done', () async {
    native.responses['add_rooms_to_space'] = {
      'addedRoomIds': ['!zoo:x', '!lab:x'],
      'failedRoomIds': <String>[],
    };
    final answer = native.gates['add_rooms_to_space'] = Completer<void>();
    model
      ..toggle('!zoo:x')
      ..toggle('!lab:x');

    final adding = model.addSelected();
    unawaited(model.addSelected());
    expect(model.isAdding, isTrue);
    answer.complete();
    await adding;

    expect(native.argsOf('add_rooms_to_space'), [
      {
        'spaceId': _space,
        'roomIds': ['!zoo:x', '!lab:x'],
      },
    ]);
    expect(reports, [(AddSpaceRoomsReport.added, null)]);
    // Busy until the page has closed.
    expect(model.isAdding, isTrue);
  });

  test('keeps only the rooms that failed chosen and offered', () async {
    native.responses['add_rooms_to_space'] = {
      'addedRoomIds': ['!zoo:x'],
      'failedRoomIds': ['!lab:x'],
      'errorCode': 'forbidden',
      'errorDetails': 'not allowed',
    };
    model
      ..toggle('!zoo:x')
      ..toggle('!lab:x');

    await model.addSelected();

    expect(model.isSelected('!lab:x'), isTrue);
    expect(model.isSelected('!zoo:x'), isFalse);
    expect(shown(), ['lab', 'Annex']);
    expect(model.isAdding, isFalse);
    expect(reports.single.$1, AddSpaceRoomsReport.addFailed);
    expect(reports.single.$2?.code, HubErrorCode.forbidden);
  });

  test('a request that failed as a whole changes no choice', () async {
    native.responses['add_rooms_to_space'] = commandFailure(
      'offline',
      'network',
    );
    model.toggle('!zoo:x');

    await model.addSelected();

    expect(model.isSelected('!zoo:x'), isTrue);
    expect(shown(), hasLength(3));
    expect(model.isAdding, isFalse);
    expect(reports.single.$2?.code, HubErrorCode.network);
  });

  test('an answer that comes once the page is gone tells nobody', () async {
    final answer = native.gates['add_rooms_to_space'] = Completer<void>();
    model.toggle('!zoo:x');
    final adding = model.addSelected();
    model.dispose();

    answer.complete();
    await adding;

    expect(reports, isEmpty);
    open();
  });
}
