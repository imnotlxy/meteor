import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/edit_room_profile_dialog.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/room_notification_mode_dialog.dart';

const _roomId = '!room:localhost';

class _FakeNative extends MeteorNative with FakeRoomLists {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();
  final savedModes = <String>[];
  NativeCommandResult? nicknameResult;

  /// Every room profile command, as its arguments with its name as
  /// `command`.
  final profileCommands = <Map<String, Object?>>[];

  /// Answers the next room profile commands in order; once it runs out, they
  /// succeed at once.
  final profileResults = <Future<NativeCommandResult>>[];

  RoomProfilePermissionsJson permissions = (
    name: true,
    topic: true,
    avatar: true,
  );
  String roomName = 'Design team';

  /// Whether the room has a name of its own rather than one computed from
  /// its members.
  bool hasExplicitName = true;
  String? canonicalAlias;
  String? topic = 'Old topic';
  bool isDirect = false;

  /// The other member of the direct chat the room details describe.
  String? directUserId;
  bool isDirectUserPresent = true;

  /// The display name `room_member_profiles` finds for [directUserId], if
  /// they have a member event.
  String? directUserName;
  String? avatarUrl = 'mxc://localhost/room';
  String? roomAvatarUrl = 'mxc://localhost/room';
  int detailsRequests = 0;

  /// Holds back the next room details answers, in order, until each one
  /// completes with the room name it reads; once it runs out, they answer at
  /// once with [roomName].
  final detailsNames = <Future<String>>[];

  /// The `upgrade` the room details offer, if any.
  Map<String, Object?>? upgrade;
  final upgradeCommands = <Map<String, Object?>>[];
  NativeCommandResult upgradeResult = NativeCommandResult(
    ok: true,
    error: null,
    json: jsonEncode('!new:localhost'),
    bytes: null,
  );

  final reportCommands = <Map<String, Object?>>[];
  NativeCommandResult reportResult = _succeeded;

  /// Holds back the report answer until it completes.
  Future<void>? reportGate;

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  void emit(String name, [Object? payload, String? accountId]) {
    _events.add(NativeEvent(name: name, payload: payload));
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (name == 'set_room_notification_mode') {
      savedModes.add(args['mode'] as String);
    }
    if (name.startsWith('set_room_') && name != 'set_room_notification_mode' ||
        name == 'remove_room_avatar') {
      profileCommands.add({'command': name, ...args});
      if (profileResults.isNotEmpty) return profileResults.removeAt(0);
    }
    if (name == 'set_my_room_nickname' && nicknameResult != null) {
      return nicknameResult!;
    }
    if (name == 'upgrade_room') {
      upgradeCommands.add(args);
      return upgradeResult;
    }
    if (name == 'report_room') {
      reportCommands.add(args);
      await reportGate;
      return reportResult;
    }
    var detailsName = roomName;
    if (name == 'room_details') {
      detailsRequests++;
      if (detailsNames.isNotEmpty) detailsName = await detailsNames.removeAt(0);
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'room_details' => jsonEncode({
          'id': _roomId,
          'name': detailsName,
          'explicitName': hasExplicitName ? detailsName : null,
          'canonicalAlias': canonicalAlias,
          'topic': topic,
          'avatarUrl': avatarUrl,
          'roomAvatarUrl': roomAvatarUrl,
          'isEncrypted': false,
          'isDirect': isDirect,
          'directPartner': directUserId == null
              ? null
              : {'userId': directUserId, 'isPresent': isDirectUserPresent},
          'joinedMembersCount': 3,
          'notificationMode': 'allMessages',
          'profilePermissions': {
            'canEditName': permissions.name,
            'canEditTopic': permissions.topic,
            'canEditAvatar': permissions.avatar,
          },
          'upgrade': upgrade,
        }),
        'room_member_profiles' => jsonEncode({
          'profiles': [
            if (directUserName case final name?)
              {'userId': directUserId, 'displayName': name, 'avatarUrl': null},
          ],
          'failedUserIds': <String>[],
        }),
        'user_presences' => jsonEncode(<Object>[]),
        'knock_requests' => jsonEncode({
          'roomId': _roomId,
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': _roomId,
          'membership': 'joined',
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

typedef RoomProfilePermissionsJson = ({bool name, bool topic, bool avatar});

const _succeeded = NativeCommandResult(
  ok: true,
  error: null,
  json: null,
  bytes: null,
);

const _forbidden = NativeCommandResult(
  ok: false,
  error: 'Your power level does not allow sending m.room.topic in this room',
  errorCode: 'forbidden',
  json: null,
  bytes: null,
);

const _unrecognized = NativeCommandResult(
  ok: false,
  error: 'M_UNRECOGNIZED: Unrecognized request',
  errorCode: 'unsupported',
  json: null,
  bytes: null,
);

const _sessionEnded = NativeCommandResult(
  ok: false,
  error: 'The session the command was issued in has ended',
  errorCode: 'sessionEnded',
  json: null,
  bytes: null,
);

Widget _app({TargetPlatform platform = TargetPlatform.android}) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  supportedLocales: AppLocalizations.supportedLocales,
  theme: ThemeData(platform: platform),
  home: const RoomDetailsPage(roomId: _roomId, roomName: 'Room'),
);

Finder get _editButton => find.byTooltip('Edit room profile');
Finder get _avatarButton => find.byTooltip('Choose avatar');

const _imagePickerChannel = MethodChannel('plugins.flutter.io/image_picker');

/// Answers gallery picks with [result], cancelled by default, and returns the
/// calls it received.
List<MethodCall> _fakeImagePicker(
  WidgetTester tester, [
  Future<Object?> Function()? result,
]) {
  final calls = <MethodCall>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    _imagePickerChannel,
    (call) async {
      calls.add(call);
      return result?.call();
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _imagePickerChannel,
      null,
    ),
  );
  return calls;
}

Future<void> _openAvatarActions(WidgetTester tester) async {
  await tester.tap(_avatarButton);
  await tester.pumpAndSettle();
}

Finder get _nameField => find.byKey(const ValueKey('room-profile-name'));
Finder get _topicField => find.byKey(const ValueKey('room-profile-topic'));

Avatar _dialogAvatar(WidgetTester tester) => tester.widget<Avatar>(
  find.descendant(
    of: find.byType(EditRoomProfileDialog),
    matching: find.byType(Avatar),
  ),
);

bool _isEnabled(WidgetTester tester, Finder field) =>
    tester.widget<TextField>(field).enabled ?? true;

Map<String, Object?> _summary(String notificationMode) => {
  'id': _roomId,
  'name': 'Room',
  'isInvited': false,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': false,
  'showsMediaPreviews': true,
  'canSendMessages': true,
  'aliases': <String>[],
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': notificationMode,
};

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('shows a mode changed on another device and lets the user '
      'restore the previous one', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        locale: Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: RoomDetailsPage(roomId: _roomId, roomName: 'Room'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('All messages'), findsOneWidget);

    native.emitRoom(_summary('mute'));
    await tester.pumpAndSettle();
    expect(find.text('Mute'), findsOneWidget);
    expect(find.text('All messages'), findsNothing);

    await tester.tap(find.text('Mute'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<RadioGroup<RoomNotificationMode>>(
            find.byType(RadioGroup<RoomNotificationMode>),
          )
          .groupValue,
      RoomNotificationMode.mute,
    );

    await tester.tap(find.text('All messages'));
    await tester.pumpAndSettle();

    expect(native.savedModes, ['allMessages']);
    expect(find.byType(RoomNotificationModeDialog), findsNothing);
    expect(find.text('All messages'), findsOneWidget);
  });

  testWidgets('a nickname that cannot be saved says so on its field, which '
      'keeps the input', (tester) async {
    final native = _FakeNative()..nicknameResult = _forbidden;
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(800, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.ancestor(
        of: find.text('My nickname in this room'),
        matching: find.byType(Column),
      ),
      matching: find.byType(TextField),
    );

    await tester.enterText(field, 'Captain');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(find.textContaining('Not allowed'), findsOneWidget);
    expect(find.text('Captain'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);

    native.nicknameResult = null;
    await tester.tap(field);
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(find.textContaining('Not allowed'), findsNothing);
  });

  group('the other member of a direct chat', () {
    testWidgets('is named with their user ID', (tester) async {
      native
        ..isDirect = true
        ..directUserId = '@bob:localhost'
        ..directUserName = 'Bob';
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      final tile = find.ancestor(
        of: find.text('@bob:localhost'),
        matching: find.byType(ListTile),
      );
      expect(
        find.descendant(of: tile, matching: find.text('Bob')),
        findsOneWidget,
      );
    });

    testWidgets('shows as their user ID alone while they have no profile', (
      tester,
    ) async {
      native
        ..isDirect = true
        ..directUserId = '@bob:localhost';
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(find.text('Chatting with'), findsOneWidget);
      expect(find.text('@bob:localhost'), findsOneWidget);
    });

    testWidgets('is not listed in any other room', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(find.text('Members'), findsOneWidget);
      expect(find.text('Chatting with'), findsNothing);
    });
  });

  testWidgets('names the room by its address rather than its ID', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(find.text(_roomId), findsOneWidget);

    native.canonicalAlias = '#design:localhost';
    native.emit('room_details_changed', _roomId);
    await tester.pumpAndSettle();
    expect(find.text('#design:localhost'), findsOneWidget);
    expect(find.text(_roomId), findsNothing);
  });

  group('room profile', () {
    testWidgets('is not offered to members who may not change any of it', (
      tester,
    ) async {
      native.permissions = (name: false, topic: false, avatar: false);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(_editButton, findsNothing);
    });

    testWidgets('only enables what the power level allows', (tester) async {
      native.permissions = (name: false, topic: true, avatar: false);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      expect(_isEnabled(tester, _nameField), isFalse);
      expect(_isEnabled(tester, _topicField), isTrue);
      expect(
        find.text("Your role in this room can't change its name"),
        findsOneWidget,
      );
      expect(
        find.text("Your role in this room can't change its avatar"),
        findsOneWidget,
      );
      expect(_avatarButton, findsNothing);
    });

    testWidgets('cancelling writes nothing', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_nameField, 'Renamed');
      await tester.enterText(_topicField, '');
      await _openAvatarActions(tester);
      await tester.tap(find.text('Remove avatar'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(find.byType(EditRoomProfileDialog), findsNothing);
      expect(native.profileCommands, isEmpty);
      expect(find.text('Design team'), findsOneWidget);
    });

    testWidgets('saves once, shows progress, and shows the change only after '
        'it is saved', (tester) async {
      final pending = Completer<NativeCommandResult>();
      native.profileResults.add(pending.future);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_nameField, '  Renamed  ');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pump();

      expect(find.text('Saving…'), findsOneWidget);
      expect(_isEnabled(tester, _nameField), isFalse);
      await tester.tap(find.text('Saving…'));
      await tester.pump();
      expect(native.profileCommands, [
        {'command': 'set_room_name', 'roomId': _roomId, 'name': 'Renamed'},
      ]);
      expect(find.text('Design team'), findsWidgets);

      native.roomName = 'Renamed';
      pending.complete(_succeeded);
      await tester.pumpAndSettle();

      expect(find.byType(EditRoomProfileDialog), findsNothing);
      expect(find.text('Renamed'), findsOneWidget);
    });

    testWidgets('a refused save explains itself in place, keeps the input '
        'and can be retried', (tester) async {
      native.profileResults.add(Future.value(_forbidden));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_topicField, 'New topic');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.byType(EditRoomProfileDialog), findsOneWidget);
      expect(
        find.text(
          'Could not change the topic: your role in this room no longer '
          'allows it. Your edits are kept.',
        ),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(
        tester.widget<TextField>(_topicField).controller?.text,
        'New topic',
      );
      expect(_isEnabled(tester, _topicField), isTrue);

      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(find.byType(EditRoomProfileDialog), findsNothing);
      expect(native.profileCommands, [
        {'command': 'set_room_topic', 'roomId': _roomId, 'topic': 'New topic'},
        {'command': 'set_room_topic', 'roomId': _roomId, 'topic': 'New topic'},
      ]);
    });

    testWidgets('a retry after a partial failure only sends what is left', (
      tester,
    ) async {
      native.profileResults
        ..add(Future.value(_succeeded))
        ..add(Future.value(_forbidden));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_nameField, 'Renamed');
      await tester.enterText(_topicField, '');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();

      expect(native.profileCommands, [
        {'command': 'set_room_name', 'roomId': _roomId, 'name': 'Renamed'},
        {'command': 'set_room_topic', 'roomId': _roomId, 'topic': null},
        {'command': 'set_room_topic', 'roomId': _roomId, 'topic': null},
      ]);
    });

    testWidgets('clearing the name falls back to the computed one', (
      tester,
    ) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_nameField, '   ');
      await tester.pump();
      native
        ..roomName = 'Alice and Bob'
        ..hasExplicitName = false;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(native.profileCommands, [
        {'command': 'set_room_name', 'roomId': _roomId, 'name': ''},
      ]);
      expect(find.byType(EditRoomProfileDialog), findsNothing);
      expect(find.text('Alice and Bob'), findsWidgets);
      expect(find.text('Design team'), findsNothing);
    });

    testWidgets('a room without a name of its own sends no empty name', (
      tester,
    ) async {
      native
        ..roomName = 'Alice and Bob'
        ..hasExplicitName = false;
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      expect(tester.widget<TextField>(_nameField).controller?.text, isEmpty);
      expect(
        tester.widget<TextField>(_nameField).decoration?.hintText,
        'Alice and Bob',
      );
      expect(
        tester
            .widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'))
            .onPressed,
        isNull,
      );

      await tester.enterText(_topicField, 'New topic');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(native.profileCommands, [
        {'command': 'set_room_topic', 'roomId': _roomId, 'topic': 'New topic'},
      ]);
    });

    testWidgets('removes the avatar', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await _openAvatarActions(tester);
      await tester.tap(find.text('Remove avatar'));
      await tester.pumpAndSettle();
      expect(_dialogAvatar(tester).avatarUrl, isNull);
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(native.profileCommands, [
        {'command': 'remove_room_avatar', 'roomId': _roomId},
      ]);
    });

    testWidgets('follows changes and permissions synced from elsewhere', (
      tester,
    ) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      expect(_editButton, findsOneWidget);
      expect(
        find.descendant(of: find.byType(AppBar), matching: _editButton),
        findsNothing,
      );

      native
        ..roomName = 'Renamed elsewhere'
        ..topic = 'Synced topic'
        ..permissions = (name: false, topic: false, avatar: false);
      native.emit('room_details_changed', '!other:localhost');
      await tester.pumpAndSettle();
      expect(find.text('Design team'), findsOneWidget);

      native.emit('room_details_changed', _roomId);
      await tester.pumpAndSettle();

      expect(find.text('Renamed elsewhere'), findsOneWidget);
      expect(find.text('Synced topic'), findsOneWidget);
      expect(_editButton, findsNothing);
    });

    testWidgets('an older reload finishing last does not bring back what it '
        'read', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      final older = Completer<String>();
      final newer = Completer<String>();
      native.detailsNames.addAll([older.future, newer.future]);
      native.emit('room_details_changed', _roomId);
      await tester.pump();
      native.emit('room_details_changed', _roomId);
      await tester.pump();

      newer.complete('Renamed elsewhere');
      await tester.pumpAndSettle();
      expect(find.text('Renamed elsewhere'), findsOneWidget);

      older.complete('Design team');
      await tester.pumpAndSettle();
      expect(find.text('Renamed elsewhere'), findsOneWidget);
      expect(find.text('Design team'), findsNothing);
    });

    testWidgets('a save still running when the session ends stops quietly '
        'once the dialog is gone', (tester) async {
      final pendingName = Completer<NativeCommandResult>();
      native.profileResults.add(pendingName.future);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_nameField, 'Renamed');
      await tester.enterText(_topicField, 'New topic');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pump();

      Navigator.of(tester.element(find.byType(RoomDetailsPage)))
          .popUntil((route) => route.isFirst);
      await tester.pumpAndSettle();
      expect(find.byType(EditRoomProfileDialog), findsNothing);

      pendingName.complete(_succeeded);
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(native.profileCommands.map((command) => command['command']), [
        'set_room_name',
      ]);
    });

    testWidgets('a save refused because the session ended closes without an '
        'error', (tester) async {
      native.profileResults.add(Future.value(_sessionEnded));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await tester.enterText(_topicField, 'New topic');
      await tester.pump();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.byType(EditRoomProfileDialog), findsNothing);
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a direct chat edits the room avatar, not the other '
        "person's", (tester) async {
      native
        ..isDirect = true
        ..avatarUrl = 'mxc://localhost/other-person'
        ..roomAvatarUrl = null;
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      expect(_dialogAvatar(tester).avatarUrl, isNull);
      expect(find.textContaining("This is the room's avatar."), findsOneWidget);
      final picks = _fakeImagePicker(tester);
      await _openAvatarActions(tester);
      expect(picks.map((call) => call.method), ['pickImage']);
      expect(find.text('Remove avatar'), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      native.roomAvatarUrl = 'mxc://localhost/room';
      native.emit('room_details_changed', _roomId);
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      expect(_dialogAvatar(tester).avatarUrl, 'mxc://localhost/room');
      await _openAvatarActions(tester);
      expect(find.text('Remove avatar'), findsOneWidget);
      expect(picks, hasLength(1));
    });

    testWidgets('a removable avatar offers a menu on desktop', (tester) async {
      final picks = _fakeImagePicker(tester);
      await tester.pumpWidget(_app(platform: TargetPlatform.linux));
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await _openAvatarActions(tester);
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byType(MenuItemButton), findsNWidgets(2));
      await tester.tap(find.text('Choose image'));
      await tester.pumpAndSettle();

      expect(picks.map((call) => call.method), ['pickImage']);
      expect(find.byType(MenuItemButton), findsNothing);
    });

    testWidgets('shows progress on the avatar while the picker is open', (
      tester,
    ) async {
      final pick = Completer<Object?>();
      _fakeImagePicker(tester, () => pick.future);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      await _openAvatarActions(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      await tester.tap(find.text('Choose image'));
      // The spinner never settles while the picker is open.
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.descendant(
          of: find.byType(EditRoomProfileDialog),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );
      expect(_avatarButton, findsNothing);

      pick.complete(null);
      await tester.pumpAndSettle();
      expect(_avatarButton, findsOneWidget);
      expect(find.text('Save'), findsOneWidget);
    });

    testWidgets('a group room needs no avatar hint', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await tester.tap(_editButton);
      await tester.pumpAndSettle();

      expect(_dialogAvatar(tester).avatarUrl, 'mxc://localhost/room');
      expect(find.textContaining("This is the room's avatar."), findsNothing);
    });
  });

  group('report room', () {
    Future<void> openReportDialog(WidgetTester tester) async {
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Report room'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Report room'));
      await tester.pumpAndSettle();
    }

    testWidgets('sends the trimmed reason and confirms the report', (
      tester,
    ) async {
      await tester.pumpWidget(_app());
      await openReportDialog(tester);

      expect(find.text('Also leave the room'), findsNothing);
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        '  spam  ',
      );
      await tester.tap(find.widgetWithText(FilledButton, 'Report'));
      await tester.pumpAndSettle();

      expect(native.reportCommands, [
        {'roomId': _roomId, 'reason': 'spam'},
      ]);
      expect(find.text('Room reported'), findsOneWidget);
      expect(find.byType(RoomDetailsPage), findsOneWidget);
    });

    testWidgets('stays open with progress until the server answers', (
      tester,
    ) async {
      final gate = Completer<void>();
      native.reportGate = gate.future;
      await tester.pumpWidget(_app());
      await openReportDialog(tester);

      await tester.tap(find.widgetWithText(FilledButton, 'Report'));
      await tester.pump();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(CircularProgressIndicator),
        ),
        findsOneWidget,
      );

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text('Room reported'), findsOneWidget);
    });

    testWidgets('cancelling sends nothing', (tester) async {
      await tester.pumpWidget(_app());
      await openReportDialog(tester);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(native.reportCommands, isEmpty);
      expect(find.text('Room reported'), findsNothing);
    });

    testWidgets('a server without room reports says so by its error code', (
      tester,
    ) async {
      native.reportResult = _unrecognized;
      await tester.pumpWidget(_app());
      await openReportDialog(tester);

      await tester.tap(find.widgetWithText(FilledButton, 'Report'));
      await tester.pumpAndSettle();

      expect(
        find.text("Could not report the room: The server doesn't support this"),
        findsOneWidget,
      );
      expect(find.text('Room reported'), findsNothing);
    });

    testWidgets('leaving as well closes the page and skips the second '
        'confirmation', (tester) async {
      final leaves = <bool>[];
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => RoomDetailsPage(
                    roomId: _roomId,
                    roomName: 'Room',
                    onLeaveRoom: ({bool confirmed = false}) =>
                        leaves.add(confirmed),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await openReportDialog(tester);

      await tester.tap(find.text('Also leave the room'));
      await tester.tap(find.widgetWithText(FilledButton, 'Report'));
      await tester.pumpAndSettle();

      expect(native.reportCommands, hasLength(1));
      expect(leaves, [true]);
      expect(find.byType(RoomDetailsPage), findsNothing);
    });
  });

  group('room upgrade', () {
    late _RecordingLinkHandler links;

    setUp(() {
      links = _RecordingLinkHandler();
      MatrixLinkRouter.instance.attach(links);
      native.upgrade = {'currentVersion': '10', 'targetVersion': '11'};
    });
    tearDown(() => MatrixLinkRouter.instance.detach(links));

    Future<void> openUpgradeDialog(WidgetTester tester) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) =>
                      const RoomDetailsPage(roomId: _roomId, roomName: 'Room'),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Upgrade room'),
        200,
        scrollable: find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await tester.ensureVisible(find.text('Upgrade room'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Upgrade room'));
      await tester.pumpAndSettle();
    }

    testWidgets('is not offered without permission or a newer version', (
      tester,
    ) async {
      native.upgrade = null;
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(find.text('Upgrade room'), findsNothing);
    });

    testWidgets('asks first and explains what happens; cancelling sends '
        'nothing', (tester) async {
      await openUpgradeDialog(tester);

      expect(find.text('Upgrade this room?'), findsOneWidget);
      expect(find.text('Room version 10 → 11'), findsOneWidget);
      expect(find.textContaining('This cannot be undone'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(native.upgradeCommands, isEmpty);
      expect(find.byType(RoomDetailsPage), findsOneWidget);
    });

    testWidgets('upgrades once confirmed and opens the new room', (
      tester,
    ) async {
      await openUpgradeDialog(tester);

      await tester.tap(find.widgetWithText(FilledButton, 'Upgrade'));
      await tester.pumpAndSettle();

      expect(native.upgradeCommands, [
        {'roomId': _roomId},
      ]);
      expect(find.byType(RoomDetailsPage), findsNothing);
      expect(links.roomLinks, [const MatrixRoomLink('!new:localhost')]);
    });

    testWidgets('a refused upgrade is explained in the dialog, not in a '
        'snackbar', (tester) async {
      native.upgradeResult = const NativeCommandResult(
        ok: false,
        error: 'Failed to upgrade the room: forbidden',
        errorCode: 'forbidden',
        json: null,
        bytes: null,
      );
      await openUpgradeDialog(tester);

      await tester.tap(find.widgetWithText(FilledButton, 'Upgrade'));
      await tester.pumpAndSettle();

      expect(find.text('Upgrade this room?'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);
      expect(find.widgetWithText(FilledButton, 'Retry'), findsOneWidget);
      expect(links.roomLinks, isEmpty);
    });
  });
}

class _RecordingLinkHandler implements MatrixLinkHandler {
  final roomLinks = <MatrixRoomLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => roomLinks.add(link);

  @override
  void openUserLink(MatrixUserLink link) {}
}
