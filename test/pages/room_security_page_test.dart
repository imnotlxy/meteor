import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/pages/room_security/room_security_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _roomId = '!room:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  /// Every command but the settings reads, as its arguments with its name as
  /// `command`.
  final commands = <Map<String, Object?>>[];

  /// Answers the next change commands in order; once it runs out, they
  /// succeed at once.
  final results = <NativeCommandResult>[];

  bool canChange = true;
  bool? isEncrypted = false;
  String joinRule = 'invite';
  List<String> allowedSpaceIds = [];
  String historyVisibility = 'shared';
  String? canonicalAlias = '#main:localhost';
  List<String> localAliases = ['#main:localhost', '#other:localhost'];
  int settingsRequests = 0;

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'room_security_settings') {
      settingsRequests++;
      return NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode(_settings()),
        bytes: null,
      );
    }
    commands.add({'command': name, ...args});
    if (results.isNotEmpty) return results.removeAt(0);
    return NativeCommandResult(
      ok: true,
      error: null,
      json: name == 'add_room_alias'
          ? jsonEncode({
              'alias': '#${args['localpart']}:localhost',
              'added': true,
              'mainAddressError': null,
            })
          : null,
      bytes: null,
    );
  }

  Map<String, Object?> _settings() => {
    'joinRule': joinRule,
    'allowedSpaceIds': allowedSpaceIds,
    'supportsRestricted': true,
    'historyVisibility': historyVisibility,
    'isEncrypted': isEncrypted,
    'isPublishedInDirectory': false,
    'canonicalAlias': canonicalAlias,
    'altAliases': <String>[],
    'localAliases': localAliases,
    'aliasServerName': 'localhost',
    'joinedSpaces': [
      {'roomId': '!space:localhost', 'name': 'Team space'},
    ],
    'permissions': {
      'canChangeJoinRule': canChange,
      'canChangeHistoryVisibility': canChange,
      'canEnableEncryption': canChange,
      'canChangeMainAddress': canChange,
    },
  };
}

const _forbidden = NativeCommandResult(
  ok: false,
  error: 'Your power level does not allow sending m.room.history_visibility',
  errorCode: 'forbidden',
  json: null,
  bytes: null,
);

Widget _app() => const MaterialApp(
  locale: Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  home: RoomSecurityPage(roomId: _roomId),
);

Future<void> _show(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1000, 2400);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_app());
  await tester.pumpAndSettle();
}

RadioListTile<T> _radio<T>(WidgetTester tester, String title) =>
    tester.widget<RadioListTile<T>>(
      find.ancestor(
        of: find.text(title),
        matching: find.byType(RadioListTile<T>),
      ),
    );

Finder get _encryptionSwitch => find.byType(SwitchListTile).first;

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('applies a new join rule and history visibility', (tester) async {
    await _show(tester);
    expect(
      find.text("You don't have permission to change these settings"),
      findsNothing,
    );

    await tester.tap(find.text('Anyone'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Members, from the moment they joined'));
    await tester.pumpAndSettle();

    expect(native.commands, [
      {
        'command': 'set_room_join_rule',
        'roomId': _roomId,
        'joinRule': 'public',
        'allowedSpaceIds': <String>[],
      },
      {
        'command': 'set_room_history_visibility',
        'roomId': _roomId,
        'historyVisibility': 'joined',
      },
    ]);
    expect(native.settingsRequests, 3);
  });

  testWidgets('lets space members in only once spaces are chosen', (
    tester,
  ) async {
    await _show(tester);

    await tester.tap(find.text('Space members'));
    await tester.pumpAndSettle();
    expect(find.text('Team space'), findsOneWidget);
    final save = find.widgetWithText(FilledButton, 'Save');
    expect(tester.widget<FilledButton>(save).onPressed, isNull);

    await tester.tap(find.text('Team space'));
    await tester.pump();
    await tester.tap(save);
    await tester.pumpAndSettle();

    expect(native.commands.single, {
      'command': 'set_room_join_rule',
      'roomId': _roomId,
      'joinRule': 'restricted',
      'allowedSpaceIds': ['!space:localhost'],
    });
  });

  testWidgets('without permission only addresses the room does not name '
      'can be added or removed', (tester) async {
    native.canChange = false;
    await _show(tester);

    expect(
      find.text(
        "You don't have permission to change these settings, "
        'but you can add addresses',
      ),
      findsOneWidget,
    );
    expect(_radio<RoomJoinRule>(tester, 'Invite only').enabled, isFalse);
    expect(
      _radio<RoomHistoryVisibility>(
        tester,
        'Members, from the moment they joined',
      ).enabled,
      isFalse,
    );
    expect(tester.widget<SwitchListTile>(_encryptionSwitch).onChanged, isNull);
    expect(find.text('Add address'), findsOneWidget);
    expect(find.byTooltip('Actions for #main:localhost'), findsNothing);

    await tester.tap(find.text('Anyone'));
    await tester.pumpAndSettle();
    expect(native.commands, isEmpty);

    await tester.tap(find.byTooltip('Actions for #other:localhost'));
    await tester.pumpAndSettle();
    expect(find.text('Make main address'), findsNothing);
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(native.commands.single, {
      'command': 'remove_room_alias',
      'roomId': _roomId,
      'alias': '#other:localhost',
    });

    native.canonicalAlias = null;
    await tester.tap(find.text('Add address'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('room-address-localpart')),
      'mine',
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();
    expect(native.commands.last['command'], 'add_room_alias');
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a room letting space members in and others ask keeps its rule '
      'when its spaces change', (tester) async {
    native.joinRule = 'knockRestricted';
    native.allowedSpaceIds = ['!space:localhost', '!far:localhost'];
    await _show(tester);

    final option = _radio<RoomJoinRule>(
      tester,
      'Space members, or ask to join',
    );
    expect(option.value, RoomJoinRule.knockRestricted);
    expect(
      find.text(
        'Members of Team space, !far:localhost can join without an invite; '
        'anyone else can ask to join',
      ),
      findsOneWidget,
    );
    expect(
      tester
          .widget<RadioGroup<RoomJoinRule>>(
            find.byType(RadioGroup<RoomJoinRule>),
          )
          .groupValue,
      RoomJoinRule.knockRestricted,
    );
    expect(find.text('Ask to join'), findsNothing);

    await tester.tap(find.text('Choose spaces'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(CheckboxListTile, '!far:localhost'));
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Save'));
    await tester.pumpAndSettle();

    expect(native.commands.single, {
      'command': 'set_room_join_rule',
      'roomId': _roomId,
      'joinRule': 'knockRestricted',
      'allowedSpaceIds': ['!space:localhost'],
    });
  });

  testWidgets('unconfirmed encryption cannot be enabled', (tester) async {
    native.isEncrypted = null;
    await _show(tester);

    expect(find.text('Confirming whether the room is encrypted'), findsOne);
    expect(find.text('Enable end-to-end encryption'), findsNothing);
    expect(find.text('End-to-end encrypted'), findsNothing);
  });

  testWidgets('encryption is only enabled after confirming', (tester) async {
    await _show(tester);

    await tester.tap(_encryptionSwitch);
    await tester.pumpAndSettle();
    expect(find.text('Enable encryption?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native.commands, isEmpty);

    await tester.tap(_encryptionSwitch);
    await tester.pumpAndSettle();
    native.isEncrypted = true;
    await tester.tap(find.widgetWithText(FilledButton, 'Enable encryption'));
    await tester.pumpAndSettle();

    expect(native.commands.single, {
      'command': 'enable_room_encryption',
      'roomId': _roomId,
    });
    expect(find.text('End-to-end encrypted'), findsOneWidget);
    expect(find.text('Enable end-to-end encryption'), findsNothing);
  });

  testWidgets('an encrypted room only shows its state', (tester) async {
    native.isEncrypted = true;
    await _show(tester);

    expect(find.text('End-to-end encrypted'), findsOneWidget);
    expect(find.byType(SwitchListTile), findsOneWidget);
  });

  testWidgets('a refused change is explained under its group', (tester) async {
    native.results.add(_forbidden);
    await _show(tester);

    await tester.tap(find.text('Members, from the moment they joined'));
    await tester.pumpAndSettle();

    expect(
      find.text('Could not change who can read history: Not allowed'),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
    final group = tester.widget<RadioGroup<RoomHistoryVisibility>>(
      find.byType(RadioGroup<RoomHistoryVisibility>),
    );
    expect(group.groupValue, RoomHistoryVisibility.shared);
  });

  testWidgets('adds an address and keeps the dialog open when it is taken', (
    tester,
  ) async {
    await _show(tester);

    await tester.tap(find.text('Add address'));
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('room-address-localpart'));
    final add = find.widgetWithText(FilledButton, 'Add');

    await tester.enterText(field, 'bad name');
    await tester.pump();
    expect(find.text("Addresses can't contain spaces, # or :"), findsOneWidget);
    expect(tester.widget<FilledButton>(add).onPressed, isNull);

    native.results.add(
      NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode({
          'alias': '#taken:localhost',
          'added': false,
          'mainAddressError': null,
        }),
        bytes: null,
      ),
    );
    await tester.enterText(field, 'taken');
    await tester.pump();
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(find.text('This address is already in use'), findsOneWidget);

    native.localAliases = [...native.localAliases, '#planning:localhost'];
    await tester.enterText(field, 'planning');
    await tester.pump();
    await tester.tap(add);
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(native.commands.map((command) => command['localpart']), [
      'taken',
      'planning',
    ]);
    expect(find.text('#planning:localhost'), findsOneWidget);
  });

  testWidgets('an address that could not become the main one stays added '
      'and can be made main again', (tester) async {
    native.canonicalAlias = null;
    native.localAliases = [];
    await _show(tester);

    native.results.add(
      NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode({
          'alias': '#planning:localhost',
          'added': true,
          'mainAddressError': 'network',
        }),
        bytes: null,
      ),
    );
    native.localAliases = ['#planning:localhost'];
    await tester.tap(find.text('Add address'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('room-address-localpart')),
      'planning',
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, 'Add'));
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.text(
        "#planning:localhost was added but couldn't be made the main "
        'address: No network connection',
      ),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.byTooltip('Actions for #planning:localhost'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Make main address'));
    await tester.pumpAndSettle();
    expect(native.commands.last, {
      'command': 'set_room_canonical_alias',
      'roomId': _roomId,
      'alias': '#planning:localhost',
    });
    expect(find.textContaining('was added but'), findsNothing);
  });

  testWidgets('makes an address the main one and removes another', (
    tester,
  ) async {
    await _show(tester);
    expect(find.text('Main address'), findsOneWidget);

    await tester.tap(find.byTooltip('Actions for #other:localhost'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Make main address'));
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Actions for #main:localhost'));
    await tester.pumpAndSettle();
    expect(find.text('Make main address'), findsNothing);
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    expect(native.commands, [
      {
        'command': 'set_room_canonical_alias',
        'roomId': _roomId,
        'alias': '#other:localhost',
      },
      {
        'command': 'remove_room_alias',
        'roomId': _roomId,
        'alias': '#main:localhost',
      },
    ]);
  });
}
