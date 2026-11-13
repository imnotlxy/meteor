import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/member_moderation_dialogs.dart';
import 'package:meteor/pages/room_members_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';

const _roomId = '!room:localhost';
const _bobId = '@bob:localhost';

Map<String, Object?> _member(
  String userId,
  String name, {
  String membership = 'joined',
  String role = 'user',
  int? powerLevel = 0,
  bool isCurrentUser = false,
  bool canKick = false,
  bool canBan = false,
  bool canUnban = false,
  bool canChangePowerLevel = false,
  String verification = 'unknown',
}) => {
  'userId': userId,
  'displayName': name,
  'avatarUrl': null,
  'membership': membership,
  'role': role,
  'isCurrentUser': isCurrentUser,
  'powerLevel': powerLevel,
  'canKick': canKick,
  'canBan': canBan,
  'canUnban': canUnban,
  'canChangePowerLevel': canChangePowerLevel,
  'verification': verification,
};

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  List<Map<String, Object?>> members = [
    _member(
      '@me:localhost',
      'Me',
      role: 'administrator',
      powerLevel: 100,
      isCurrentUser: true,
      canChangePowerLevel: true,
    ),
    _member(
      _bobId,
      'Bob',
      canKick: true,
      canBan: true,
      canChangePowerLevel: true,
    ),
    _member(
      '@carol:localhost',
      'Carol',
      role: 'administrator',
      powerLevel: 100,
    ),
  ];
  int? maxGrantablePowerLevel = 100;
  int memberRequests = 0;

  /// Hold back the answers to the next member listings in order, each with
  /// the members as they were when it was requested.
  final memberAnswers = <Completer<void>>[];

  /// Every moderation command, as its arguments with its name as `command`.
  final moderationCommands = <Map<String, Object?>>[];

  /// Answers the next moderation commands in order; once it runs out, they
  /// succeed at once.
  final moderationResults = <Future<NativeCommandResult>>[];

  static const _moderationCommands = {
    'kick_room_member',
    'ban_room_member',
    'unban_room_member',
    'set_room_member_power_level',
    'acknowledge_identity_change',
    'start_user_verification',
  };

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) {
    _events.add(NativeEvent(name: name, payload: payload));
  }

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    if (_moderationCommands.contains(name)) {
      moderationCommands.add({'command': name, ...args});
      if (moderationResults.isNotEmpty) return moderationResults.removeAt(0);
    }
    final json = switch (name) {
      'room_members' => jsonEncode({
        'members': members,
        'canChangePowerLevels': true,
        'maxGrantablePowerLevel': maxGrantablePowerLevel,
        'defaultPowerLevel': 0,
        'canNotifyRoom': false,
      }),
      'user_presences' => '[]',
      _ => null,
    };
    if (name == 'room_members') {
      memberRequests++;
      if (memberAnswers.isNotEmpty) await memberAnswers.removeAt(0).future;
    }
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

const _succeeded = NativeCommandResult(
  ok: true,
  error: null,
  json: null,
  bytes: null,
);

const _forbidden = NativeCommandResult(
  ok: false,
  error: 'Your power level does not allow you to remove @bob:localhost',
  errorCode: 'forbidden',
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
  home: const RoomMembersPage(roomId: _roomId, roomName: 'Room'),
);

Finder _actionsButtonOf(String userId) =>
    find.byKey(ValueKey('member-actions-$userId'));

Future<void> _openActions(WidgetTester tester, String userId) async {
  await tester.ensureVisible(_actionsButtonOf(userId));
  await tester.pumpAndSettle();
  await tester.tap(_actionsButtonOf(userId));
  await tester.pumpAndSettle();
}

Future<void> _choose(WidgetTester tester, String action) async {
  await tester.tap(find.text(action).last);
  await tester.pumpAndSettle();
}

Finder get _dialog => find.byType(AlertDialog);
Finder _inDialog(Finder finder) =>
    find.descendant(of: _dialog, matching: finder);
Finder get _reasonField =>
    find.byKey(const ValueKey('member-moderation-reason'));

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  group('member actions', () {
    testWidgets('are only offered for members the user may moderate', (
      tester,
    ) async {
      native.members[1] = _member(_bobId, 'Bob', canKick: true);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(_actionsButtonOf('@carol:localhost'), findsNothing);
      expect(_actionsButtonOf(_bobId), findsOneWidget);

      await _openActions(tester, _bobId);
      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('Remove from room'), findsOneWidget);
      expect(find.text('Ban'), findsNothing);
      expect(find.text('Change role'), findsNothing);
      expect(find.text(_bobId), findsWidgets);
    });

    testWidgets('open from a menu on desktop', (tester) async {
      await tester.pumpWidget(_app(platform: TargetPlatform.linux));
      await tester.pumpAndSettle();

      await _openActions(tester, _bobId);
      expect(find.byType(MenuItemButton), findsNWidgets(3));
      expect(find.byType(BottomSheet), findsNothing);
      await _choose(tester, 'Ban');
      expect(_inDialog(find.text('Ban Bob?')), findsOneWidget);
    });

    testWidgets('offer revoking an invitation instead of removing', (
      tester,
    ) async {
      native.members[1] = _member(
        _bobId,
        'Bob',
        membership: 'invited',
        canKick: true,
      );
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      await _openActions(tester, _bobId);
      await _choose(tester, 'Revoke invitation');
      expect(
        _inDialog(find.text('Revoke the invitation for Bob?')),
        findsOneWidget,
      );
    });

    testWidgets('follow sync', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      expect(_actionsButtonOf(_bobId), findsOneWidget);

      native.members[1] = _member(_bobId, 'Bob');
      native.emit('room_details_changed', _roomId);
      await tester.pumpAndSettle();
      expect(_actionsButtonOf(_bobId), findsNothing);
    });

    testWidgets('keep the latest list when refreshes finish out of order', (
      tester,
    ) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      final earlier = Completer<void>();
      final later = Completer<void>();
      native.memberAnswers.addAll([earlier, later]);
      native.members[1] = _member(_bobId, 'Bob (earlier)');
      native.emit('room_details_changed', _roomId);
      await tester.pump();
      native.members[1] = _member(_bobId, 'Bob (later)');
      native.emit('room_details_changed', _roomId);
      await tester.pump();

      later.complete();
      await tester.pumpAndSettle();
      earlier.complete();
      await tester.pumpAndSettle();
      expect(find.text('Bob (later)'), findsOneWidget);
      expect(find.text('Bob (earlier)'), findsNothing);
    });
  });

  group('confirmation', () {
    testWidgets('names the member and what the action does', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Remove from room');

      expect(
        _inDialog(find.text('Remove Bob from this room?')),
        findsOneWidget,
      );
      expect(_inDialog(find.text('Bob')), findsOneWidget);
      expect(_inDialog(find.text(_bobId)), findsOneWidget);
      expect(
        _inDialog(find.textContaining('They can join again if invited')),
        findsOneWidget,
      );
      expect(_reasonField, findsOneWidget);
    });

    testWidgets('cancelling sends nothing', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Ban');
      await tester.enterText(_reasonField, 'spam');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      expect(_dialog, findsNothing);
      expect(native.moderationCommands, isEmpty);
    });

    testWidgets('sends the reason once while it is being applied', (
      tester,
    ) async {
      final result = Completer<NativeCommandResult>();
      native.moderationResults.add(result.future);
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final requestsBefore = native.memberRequests;
      await _openActions(tester, _bobId);
      await _choose(tester, 'Ban');
      await tester.enterText(_reasonField, 'spam');
      await tester.tap(_inDialog(find.text('Ban')));
      await tester.pump();

      expect(_inDialog(find.text('Applying…')), findsOneWidget);
      expect(tester.widget<TextField>(_reasonField).enabled, isFalse);
      await tester.tap(_inDialog(find.text('Applying…')));
      await tester.tap(_inDialog(find.text('Cancel')));
      await tester.pump();
      expect(native.moderationCommands, [
        {
          'command': 'ban_room_member',
          'roomId': _roomId,
          'userId': _bobId,
          'reason': 'spam',
        },
      ]);
      expect(_dialog, findsOneWidget);
      expect(
        native.memberRequests,
        requestsBefore,
        reason: 'nothing shows as applied before the server confirms it',
      );

      result.complete(_succeeded);
      await tester.pumpAndSettle();
      expect(_dialog, findsNothing);
      expect(native.memberRequests, requestsBefore + 1);
    });

    testWidgets('a failure keeps the reason in place for a retry', (
      tester,
    ) async {
      native.moderationResults.add(Future.value(_forbidden));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Remove from room');
      await tester.enterText(_reasonField, 'off topic');
      await tester.tap(_inDialog(find.text('Remove')));
      await tester.pumpAndSettle();

      expect(_dialog, findsOneWidget);
      expect(
        find.text(
          'Could not remove Bob: your role in this room does not allow it '
          'any more.',
        ),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(
        tester.widget<TextField>(_reasonField).controller?.text,
        'off topic',
      );

      await tester.tap(_inDialog(find.text('Retry')));
      await tester.pumpAndSettle();
      expect(native.moderationCommands, hasLength(2));
      expect(native.moderationCommands.last['reason'], 'off topic');
      expect(_dialog, findsNothing);
    });

    testWidgets('a failure makes room for its message instead of pushing '
        'the buttons down at once', (tester) async {
      native.moderationResults.add(Future.value(_forbidden));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Remove from room');
      await tester.tap(_inDialog(find.text('Remove')));
      final failure = find.text(
        'Could not remove Bob: your role in this room does not allow it '
        'any more.',
      );
      while (failure.evaluate().isEmpty) {
        await tester.pump();
      }
      final reveal = find.ancestor(
        of: failure,
        matching: find.byType(MotionReveal),
      );
      final buttonTop = tester.getTopLeft(_inDialog(find.text('Retry'))).dy;

      await tester.pump(const Duration(milliseconds: 100));
      final halfway = tester.getSize(reveal).height;
      final fullHeight = tester
          .getSize(
            find.ancestor(of: failure, matching: find.byType(Padding)).first,
          )
          .height;
      expect(halfway, inExclusiveRange(0, fullHeight));
      final buttonHalfway = tester.getTopLeft(_inDialog(find.text('Retry'))).dy;

      await tester.pumpAndSettle();
      expect(tester.getSize(reveal).height, fullHeight);
      final buttonEnd = tester.getTopLeft(_inDialog(find.text('Retry'))).dy;
      // The dialog grows around its center, so its buttons go down by half of
      // what it grows, and halfway they are in between.
      expect(buttonEnd, isNot(buttonTop));
      expect(
        (buttonHalfway - buttonTop).abs(),
        inExclusiveRange(0, (buttonEnd - buttonTop).abs()),
      );
    });

    testWidgets('closes without an error once the session ended', (
      tester,
    ) async {
      native.moderationResults.add(Future.value(_sessionEnded));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Remove from room');
      await tester.tap(_inDialog(find.text('Remove')));
      await tester.pumpAndSettle();

      expect(_dialog, findsNothing);
      expect(find.textContaining('signed out'), findsNothing);
    });

    testWidgets('unbans banned members', (tester) async {
      native.members[1] = _member(
        _bobId,
        'Bob',
        membership: 'banned',
        canUnban: true,
      );
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Unban');

      expect(_reasonField, findsNothing);
      await tester.tap(_inDialog(find.text('Unban')));
      await tester.pumpAndSettle();
      expect(native.moderationCommands, [
        {'command': 'unban_room_member', 'roomId': _roomId, 'userId': _bobId},
      ]);
    });
  });

  group('changing roles', () {
    Future<void> openRoleDialog(WidgetTester tester, String userId) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, userId);
      await _choose(tester, 'Change role');
    }

    Finder option(String label) =>
        _inDialog(find.widgetWithText(ListTile, label));

    testWidgets('only offers levels up to the own one', (tester) async {
      native.maxGrantablePowerLevel = 50;
      await openRoleDialog(tester, _bobId);

      expect(option('Admin'), findsNothing);
      expect(option('Moderator'), findsOneWidget);
      expect(option('Member'), findsOneWidget);
      expect(option('Custom level'), findsOneWidget);

      await tester.tap(option('Custom level'));
      await tester.pumpAndSettle();
      final customLevel = find.byKey(
        const ValueKey('member-role-custom-level'),
      );
      await tester.enterText(customLevel, '75');
      await tester.pump();
      expect(
        find.text('Enter a whole number no higher than 50'),
        findsOneWidget,
      );
      final submit = tester.widget<FilledButton>(
        _inDialog(find.widgetWithText(FilledButton, 'Change role')),
      );
      expect(submit.onPressed, isNull);

      await tester.enterText(customLevel, '25');
      await tester.pump();
      expect(find.text('Member (0) → Custom level (25)'), findsOneWidget);
      await tester.tap(_inDialog(find.text('Change role')));
      await tester.pumpAndSettle();
      expect(native.moderationCommands, [
        {
          'command': 'set_room_member_power_level',
          'roomId': _roomId,
          'userId': _bobId,
          'powerLevel': 25,
        },
      ]);
    });

    testWidgets('lets a creator grant any level', (tester) async {
      native.maxGrantablePowerLevel = null;
      await openRoleDialog(tester, _bobId);
      expect(option('Admin'), findsOneWidget);

      await tester.tap(option('Custom level'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('member-role-custom-level')),
        '150',
      );
      await tester.pump();
      expect(find.textContaining('At most'), findsNothing);
      expect(find.text('Member (0) → Admin (150)'), findsOneWidget);
      expect(find.textContaining('same level as you'), findsNothing);
    });

    testWidgets('warns about promoting someone to the own level', (
      tester,
    ) async {
      await openRoleDialog(tester, _bobId);
      await tester.tap(option('Admin'));
      await tester.pumpAndSettle();

      expect(find.text('Member (0) → Admin (100)'), findsOneWidget);
      expect(find.textContaining('same level as you'), findsOneWidget);
    });

    testWidgets('warns that lowering the own role cannot be undone', (
      tester,
    ) async {
      await openRoleDialog(tester, '@me:localhost');
      expect(find.text('Change your role'), findsOneWidget);
      final submit = find.widgetWithText(FilledButton, 'Change role');
      expect(tester.widget<FilledButton>(submit).onPressed, isNull);

      await tester.tap(option('Moderator'));
      await tester.pumpAndSettle();
      expect(find.text('Admin (100) → Moderator (50)'), findsOneWidget);
      expect(find.textContaining('cannot undo this yourself'), findsOneWidget);
    });

    testWidgets('a refused change keeps the choice for a retry', (
      tester,
    ) async {
      native.moderationResults.add(Future.value(_forbidden));
      await openRoleDialog(tester, _bobId);
      await tester.tap(option('Moderator'));
      await tester.pumpAndSettle();
      await tester.tap(_inDialog(find.text('Change role')));
      await tester.pumpAndSettle();

      expect(
        find.textContaining('Could not change the role of Bob'),
        findsOneWidget,
      );
      expect(find.text('Member (0) → Moderator (50)'), findsOneWidget);
      await tester.tap(_inDialog(find.text('Retry')));
      await tester.pumpAndSettle();
      expect(native.moderationCommands, hasLength(2));
      expect(native.moderationCommands.last['powerLevel'], 50);
      expect(find.byType(ChangeMemberRoleDialog), findsNothing);
    });
  });

  group('identity', () {
    testWidgets('shows verified and changed identities', (tester) async {
      native.members[1] = _member(
        _bobId,
        'Bob',
        verification: 'verificationViolation',
      );
      native.members[2] = _member(
        '@carol:localhost',
        'Carol',
        verification: 'verified',
      );
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();

      expect(find.text('Identity changed'), findsOneWidget);
      expect(find.text('Verified'), findsOneWidget);
      expect(_actionsButtonOf('@carol:localhost'), findsNothing);

      await _openActions(tester, _bobId);
      expect(find.text('Verify again'), findsOneWidget);
      expect(find.text('Accept new identity'), findsOneWidget);
    });

    testWidgets('accepting a changed identity refreshes the member', (
      tester,
    ) async {
      native.members[1] = _member(_bobId, 'Bob', verification: 'pinViolation');
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      expect(find.text('Verify again'), findsNothing);

      native.members[1] = _member(_bobId, 'Bob', verification: 'unverified');
      await _choose(tester, 'Accept new identity');

      expect(native.moderationCommands, [
        {'command': 'acknowledge_identity_change', 'userId': _bobId},
      ]);
      expect(find.text('Identity changed'), findsNothing);
      expect(_actionsButtonOf(_bobId), findsNothing);
    });

    testWidgets('a failed acceptance is explained on the card', (tester) async {
      native.members[1] = _member(_bobId, 'Bob', verification: 'pinViolation');
      native.moderationResults.add(Future.value(_sessionEnded));
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      await _openActions(tester, _bobId);
      await _choose(tester, 'Accept new identity');

      expect(
        find.textContaining('Could not accept the new identity'),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('verifying a member elsewhere shows them as verified', (
      tester,
    ) async {
      native.members[1] = _member(_bobId, 'Bob', verification: 'unverified');
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final requests = native.memberRequests;
      expect(find.text('Verified'), findsNothing);

      native.members[1] = _member(_bobId, 'Bob', verification: 'verified');
      native.emit('user_identities_changed', {
        'userIds': [_bobId],
        'ownIdentityChanged': false,
      });
      await tester.pumpAndSettle();

      expect(native.memberRequests, requests + 1);
      expect(find.text('Verified'), findsOneWidget);
    });

    testWidgets('identity changes of non-members are ignored', (tester) async {
      await tester.pumpWidget(_app());
      await tester.pumpAndSettle();
      final requests = native.memberRequests;

      native.emit('user_identities_changed', {
        'userIds': ['@stranger:localhost'],
        'ownIdentityChanged': false,
      });
      await tester.pumpAndSettle();
      expect(native.memberRequests, requests);

      native.emit('user_identities_changed', {
        'userIds': <String>[],
        'ownIdentityChanged': true,
      });
      await tester.pumpAndSettle();
      expect(native.memberRequests, requests + 1);
    });
  });
}
