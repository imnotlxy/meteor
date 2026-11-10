import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

const _bobId = '@bob:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  String status = 'verified';
  int statusRequests = 0;

  /// Holds back the answers to the next status queries in order, each with
  /// the status as it was when it was queried.
  final statusAnswers = <Completer<void>>[];

  final acknowledged = <String>[];

  List<String> ignoredUsers = [];
  final setIgnoredRequests = <bool>[];

  /// Holds back the answer to the next ignored users query, with the users
  /// as they were when it was queried.
  Completer<void>? ignoredUsersAnswer;

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    switch (name) {
      case 'user_verification_status':
        statusRequests++;
        final answer = jsonEncode({'userId': _bobId, 'status': status});
        if (statusAnswers.isNotEmpty) {
          await statusAnswers.removeAt(0).future;
        }
        return NativeCommandResult(
          ok: true,
          error: null,
          json: answer,
          bytes: null,
        );
      case 'acknowledge_identity_change':
        acknowledged.add(args['userId']! as String);
        status = 'unverified';
        return const NativeCommandResult(
          ok: true,
          error: null,
          json: 'null',
          bytes: null,
        );
      case 'ignored_users':
        final answer = jsonEncode(ignoredUsers);
        final hold = ignoredUsersAnswer;
        ignoredUsersAnswer = null;
        await hold?.future;
        return NativeCommandResult(
          ok: true,
          error: null,
          json: answer,
          bytes: null,
        );
      case 'set_user_ignored':
        setIgnoredRequests.add(args['ignored']! as bool);
        return const NativeCommandResult(
          ok: true,
          error: null,
          json: 'null',
          bytes: null,
        );
      case 'account_info':
        return NativeCommandResult(
          ok: true,
          error: null,
          json: jsonEncode({'matrixId': '@me:localhost', 'displayName': 'Me'}),
          bytes: null,
        );
      default:
        return const NativeCommandResult(
          ok: false,
          error: 'not faked',
          json: null,
          bytes: null,
        );
    }
  }
}

Widget _app({String userId = _bobId, bool fromDirectChat = false}) =>
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: UserProfilePage(
        userId: userId,
        displayName: 'Bob',
        fromDirectChat: fromDirectChat,
      ),
    );

Finder get _verifiedMark => find.byIcon(Icons.verified_rounded);

Finder get _changedNotice => find.text('Bob\'s identity has changed');

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('opened from the direct chat with the user, offers verifying '
      'them but not the chat again', (tester) async {
    native.status = 'unverified';
    await tester.pumpWidget(_app(fromDirectChat: true));
    await tester.pumpAndSettle();

    expect(find.text('Message'), findsNothing);
    expect(
      tester
          .widget<OutlinedButton>(
            find.ancestor(
              of: find.text('Verify'),
              matching: find.bySubtype<OutlinedButton>(),
            ),
          )
          .enabled,
      isTrue,
    );
  });

  testWidgets('offers messaging and verifying others, not oneself', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(find.text('Message'), findsOneWidget);

    await tester.pumpWidget(_app(userId: '@me:localhost'));
    await tester.pumpAndSettle();
    expect(find.text('Message'), findsNothing);
    expect(find.text('Verify'), findsNothing);
  });

  testWidgets('copies a matrix.to link to the profile', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied.add((call.arguments as Map)['text'] as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Copy link to profile'));
    await tester.pumpAndSettle();

    expect(copied, ['https://matrix.to/#/%40bob%3Alocalhost']);
    expect(find.text('Link copied'), findsOneWidget);
  });

  testWidgets('follows identity changes of the user', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(_verifiedMark, findsWidgets);
    expect(_changedNotice, findsNothing);

    native.status = 'verificationViolation';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(_verifiedMark, findsNothing);
    expect(_changedNotice, findsOneWidget);

    // Accepted elsewhere, e.g. from the chat banner.
    native.status = 'unverified';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(_changedNotice, findsNothing);
  });

  testWidgets('withdraws a verification only once the card asked again', (
    tester,
  ) async {
    native.status = 'verificationViolation';
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(find.text('Got it'), findsNothing);

    await tester.tap(find.text('Withdraw verification'));
    await tester.pumpAndSettle();
    expect(native.acknowledged, isEmpty);
    expect(find.textContaining('Withdraw your verification of Bob?'), findsOne);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(native.acknowledged, isEmpty);
    expect(find.text('Withdraw verification'), findsOne);

    await tester.tap(find.text('Withdraw verification'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Withdraw'));
    await tester.pumpAndSettle();

    expect(native.acknowledged, [_bobId]);
    expect(_changedNotice, findsNothing);
  });

  testWidgets('a changed identity never verified is accepted at once', (
    tester,
  ) async {
    native.status = 'pinViolation';
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    expect(find.text('Withdraw verification'), findsNothing);

    await tester.tap(find.text('Got it'));
    await tester.pumpAndSettle();

    expect(native.acknowledged, [_bobId]);
  });

  testWidgets('ignores identity changes of other users', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    final requests = native.statusRequests;

    native.emit('user_identities_changed', {
      'userIds': ['@carol:localhost'],
      'ownIdentityChanged': false,
    });
    await tester.pumpAndSettle();
    expect(native.statusRequests, requests);
  });

  testWidgets('an older status answering last does not win', (tester) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    final older = Completer<void>();
    final newer = Completer<void>();
    native.statusAnswers.addAll([older, newer]);
    native.status = 'verificationViolation';
    native.emit('user_identities_changed', {
      'userIds': [_bobId],
      'ownIdentityChanged': false,
    });
    await tester.pump();
    native.status = 'unverified';
    native.emit('user_identities_changed', {
      'userIds': <String>[],
      'ownIdentityChanged': true,
    });
    await tester.pump();

    newer.complete();
    await tester.pumpAndSettle();
    older.complete();
    await tester.pumpAndSettle();
    expect(_changedNotice, findsNothing);
    expect(_verifiedMark, findsNothing);
  });

  testWidgets('pressing Enter twice on block opens one confirmation', (
    tester,
  ) async {
    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    // Taps cannot do this: the dialog's barrier takes the second one.
    String? focusedTileTitle() {
      final focused = FocusManager.instance.primaryFocus?.context as Element?;
      final title = focused?.findAncestorWidgetOfExactType<ListTile>()?.title;
      return title is Text ? title.data : null;
    }

    for (var i = 0; i < 20 && focusedTileTitle() != 'Block user'; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(focusedTileTitle(), 'Block user');

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);

    await tester.tap(find.widgetWithText(FilledButton, 'Block'));
    await tester.pumpAndSettle();
    expect(native.setIgnoredRequests, [true]);
    expect(find.text('Unblock user'), findsOneWidget);
  });

  testWidgets('the first load answering after a block does not undo it', (
    tester,
  ) async {
    final firstLoad = native.ignoredUsersAnswer = Completer<void>();
    await tester.pumpWidget(_app());
    await tester.pump();
    native.emit('ignored_users', <String>[]);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Block user'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Block'));
    await tester.pumpAndSettle();
    expect(find.text('Unblock user'), findsOneWidget);

    firstLoad.complete();
    await tester.pumpAndSettle();
    expect(find.text('Unblock user'), findsOneWidget);
  });
}
