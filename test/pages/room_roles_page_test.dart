import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_power_levels.dart';
import 'package:meteor/pages/room_roles/room_roles_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _roomId = '!room:localhost';
const _me = '@me:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  /// Every change command, as its arguments with its name as `command`.
  final commands = <Map<String, Object?>>[];

  bool canChange = true;
  int ownLevel = 100;
  Map<String, int> levels = {
    'sendMessages': 0,
    'invite': 50,
    'kick': 25,
    'ban': 100,
    'changePowerLevels': 100,
  };

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    final json = switch (name) {
      'room_power_level_settings' => _settings(),
      'room_members' => _members(),
      _ => null,
    };
    if (json == null) commands.add({'command': name, ...args});
    return NativeCommandResult(
      ok: true,
      error: null,
      json: json == null ? null : jsonEncode(json),
      bytes: null,
    );
  }

  Map<String, Object?> _settings() => {
    'thresholds': [
      for (final action in PowerLevelAction.values)
        {
          'action': action.name,
          'level': levels[action.name] ?? 50,
          'canChange': canChange && (levels[action.name] ?? 50) <= ownLevel,
        },
    ],
    'ownLevel': ownLevel,
    'canChange': canChange,
    'usersDefault': 0,
  };

  Map<String, Object?> _members() => {
    'members': [
      _member(_me, 'Me', ownLevel, isCurrentUser: true),
      _member('@ada:localhost', 'Ada', 100),
      _member('@mo:localhost', 'Mo', 50),
      _member('@bob:localhost', 'Bob', 0),
    ],
    'canChangePowerLevels': canChange,
    'maxGrantablePowerLevel': ownLevel,
    'defaultPowerLevel': 0,
  };

  Map<String, Object?> _member(
    String userId,
    String name,
    int level, {
    bool isCurrentUser = false,
  }) => {
    'userId': userId,
    'displayName': name,
    'avatarUrl': null,
    'membership': 'joined',
    'role': switch (level) {
      >= 100 => 'administrator',
      >= 50 => 'moderator',
      _ => 'user',
    },
    'isCurrentUser': isCurrentUser,
    'powerLevel': level,
    'canKick': false,
    'canBan': false,
    'canUnban': false,
    'canChangePowerLevel': canChange && (isCurrentUser || level < ownLevel),
    'verification': 'unknown',
  };
}

Future<void> _show(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1000, 3000);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    const MaterialApp(
      locale: Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: RoomRolesPage(roomId: _roomId),
    ),
  );
  await tester.pumpAndSettle();
}

Finder _threshold(String label) => find.ancestor(
  of: find.text(label),
  matching: find.byType(PowerLevelThresholdTile),
);

Future<void> _openThreshold(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pumpAndSettle();
}

Finder _menuItem(String label) =>
    find.widgetWithText(CheckedPopupMenuItem<int>, label);

CheckedPopupMenuItem<int> _option(WidgetTester tester, String label) =>
    tester.widget<CheckedPopupMenuItem<int>>(
      find.ancestor(
        of: find.text(label).last,
        matching: find.byType(CheckedPopupMenuItem<int>),
      ),
    );

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  test('only 0, 50 and 100 are roles; anything else is custom', () {
    expect(PowerLevelRole.forLevel(0), PowerLevelRole.member);
    expect(PowerLevelRole.forLevel(50), PowerLevelRole.moderator);
    expect(PowerLevelRole.forLevel(100), PowerLevelRole.administrator);
    for (final custom in [-1, 1, 25, 75, 99, 101]) {
      expect(PowerLevelRole.forLevel(custom), isNull);
    }
  });

  testWidgets('lists admins and moderators and shows each threshold as a '
      'role', (tester) async {
    await _show(tester);

    expect(find.text('Ada'), findsOneWidget);
    expect(find.text('Mo'), findsOneWidget);
    expect(find.text('Bob'), findsNothing);
    expect(
      find.descendant(
        of: _threshold('Send messages'),
        matching: find.text('Member'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _threshold('Invite people'),
        matching: find.text('Moderator'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _threshold('Ban people'),
        matching: find.text('Admin'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _threshold('Remove people'),
        matching: find.text('Custom (25)'),
      ),
      findsOneWidget,
    );
  });

  testWidgets('keeps a custom level unless another role is picked', (
    tester,
  ) async {
    await _show(tester);

    await _openThreshold(tester, 'Remove people');
    expect(_option(tester, 'Custom (25)').checked, isTrue);
    await tester.tap(_menuItem('Custom (25)'));
    await tester.pumpAndSettle();
    expect(native.commands, isEmpty);

    await _openThreshold(tester, 'Remove people');
    await tester.tap(_menuItem('Moderator'));
    await tester.pumpAndSettle();
    expect(native.commands, [
      {
        'command': 'set_room_power_level_threshold',
        'roomId': _roomId,
        'action': 'kick',
        'powerLevel': 50,
      },
    ]);
  });

  testWidgets('roles above the own level cannot be chosen', (tester) async {
    native.ownLevel = 50;
    native.levels['changePowerLevels'] = 50;
    await _show(tester);

    expect(
      find.descendant(
        of: _threshold('Ban people'),
        matching: find.text('Admin · Needs a higher role than yours'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: _threshold('Ban people'),
        matching: find.byType(PopupMenuButton<int>),
      ),
      findsNothing,
    );

    await _openThreshold(tester, 'Invite people');
    expect(_option(tester, 'Admin').enabled, isFalse);
    expect(_option(tester, 'Member').enabled, isTrue);
  });

  testWidgets('removing the own role needs a confirmation', (tester) async {
    await _show(tester);

    Future<void> removeOwnRole() async {
      await tester.tap(find.byTooltip('Role actions for Me'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Remove role'));
      await tester.pumpAndSettle();
    }

    await removeOwnRole();
    expect(find.text('Remove your own role?'), findsOneWidget);
    expect(
      find.textContaining(
        'You will no longer be able to change roles and permissions',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native.commands, isEmpty);

    await removeOwnRole();
    await tester.tap(find.text('Remove my role'));
    await tester.pumpAndSettle();
    expect(native.commands, [
      {
        'command': 'set_room_member_power_level',
        'roomId': _roomId,
        'userId': _me,
        'powerLevel': 0,
      },
    ]);
  });

  testWidgets('changing the own role below the permissions threshold warns '
      'that it cannot be changed back', (tester) async {
    await _show(tester);

    await tester.tap(find.byTooltip('Role actions for Me'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change role'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(ListTile, 'Moderator'),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.textContaining(
        'You will no longer be able to change roles and permissions',
      ),
      findsOneWidget,
    );
    expect(native.commands, isEmpty);
  });

  testWidgets('removing the role of someone else applies at once', (
    tester,
  ) async {
    await _show(tester);

    await tester.tap(find.byTooltip('Role actions for Mo'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove role'));
    await tester.pumpAndSettle();

    expect(find.text('Remove your own role?'), findsNothing);
    expect(native.commands.single, {
      'command': 'set_room_member_power_level',
      'roomId': _roomId,
      'userId': '@mo:localhost',
      'powerLevel': 0,
    });
  });

  testWidgets('without permission everything is read-only', (tester) async {
    native.canChange = false;
    await _show(tester);

    expect(
      find.text("You don't have permission to change roles or permissions"),
      findsOneWidget,
    );
    expect(find.byType(PopupMenuButton<int>), findsNothing);
    expect(find.byTooltip('Role actions for Mo'), findsNothing);
    expect(
      find.descendant(
        of: _threshold('Remove people'),
        matching: find.text('Custom (25)'),
      ),
      findsOneWidget,
    );
  });
}
