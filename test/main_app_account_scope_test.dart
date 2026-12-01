import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_fonts.dart';

import 'support/builders.dart';
import 'support/fake_native.dart';
import 'support/test_settings.dart';

const _first = 'first';
const _second = 'second';

Map<String, Object?> _typing(String roomId, String name) => {
  'roomId': roomId,
  'users': [
    {'userId': '@$name:localhost', 'displayName': name},
  ],
};

/// Answers each account with its own: [of] by account and command name,
/// before what [FakeNative.responses] has for every account.
class _Accounts extends FakeNative {
  _Accounts()
    : super(
        responses: {
          ...chatRoomResponses,
          'space_list': <Object>[],
          'account_management': {'isExternal': false},
          'user_presences': <Object>[],
          'transfer_list': <Object>[],
          'all_typing_users': <Object>[],
          'verification_status': noVerifications,
        },
        failUnanswered: true,
      );

  final Map<(String, String), Object?> of = {};

  /// Held back by account and command name.
  final Map<(String, String), Completer<void>> held = {};

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands.add((
      name: name,
      args: args,
      payload: payload,
      accountId: accountId,
    ));
    final key = (accountId ?? '', name);
    await held[key]?.future;
    return of.containsKey(key)
        ? commandAnswer(of[key])
        : onCommand(name, args, payload);
  }
}

/// What the app holds of an account goes with the session it was made in:
/// the next session, of another account or of the same, starts with none of
/// it, and nothing of the session before reaches it afterwards.
void main() {
  late _Accounts native;

  setUp(() {
    native = _Accounts()
      ..setRooms([roomJson(id: '!lab:localhost', name: 'Rocket lab')], _first)
      ..setRooms([roomJson(id: '!pad:localhost', name: 'Launch pad')], _second)
      ..of[(_first, 'recent_emoji')] = ['🚀']
      ..of[(_second, 'recent_emoji')] = ['🌙']
      ..of[(_first, 'account_info')] = {
        'matrixId': '@first:localhost',
        'displayName': 'First',
      }
      ..of[(_second, 'account_info')] = {
        'matrixId': '@second:localhost',
        'displayName': 'Second',
      };
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> launch(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1400, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MainApp(
        dataDir: '/unused',
        settings: createTestSettings(),
        initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
      ),
    );
  }

  /// As Rust starts the session of [account]: it comes in front, then says
  /// that it runs.
  Future<void> start(
    WidgetTester tester,
    String account, {
    bool byLogin = false,
  }) async {
    native.emit('foreground_account', account);
    if (byLogin) {
      native.emit('login_completed', {'success': true});
    } else {
      native.emit('session_restored', true);
    }
    await tester.pumpAndSettle();
    expect(find.byType(RoomListPage), findsOneWidget);
  }

  /// As Rust ends the running session to start another account's.
  /// Lets what was emitted reach the app and shows it. Not until nothing
  /// moves any more: the page between two sessions spins for as long as it
  /// shows, as do the dots of someone typing.
  Future<void> deliver(WidgetTester tester) async {
    await tester.idle();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  /// As Rust ends the running session to start another account's.
  Future<void> switchAway(WidgetTester tester) async {
    native
      ..emit('account_switching', {'signedOut': false})
      ..emit('foreground_account', null);
    await deliver(tester);
    expect(find.byType(RoomListPage), findsNothing);
  }

  AccountScope scopeOf(WidgetTester tester) =>
      AccountScope.of(tester.element(find.byType(RoomListPage)));

  List<String> typingIn(AccountScope scope, String roomId) => [
    for (final user in scope.typing.watch(roomId).value) user.displayName,
  ];

  testWidgets('each session has a scope of its own account, which every '
      'route finds', (tester) async {
    await launch(tester);
    await start(tester, _first);
    final first = scopeOf(tester);

    expect(first.accountId, _first);
    expect(first.isDisposed, isFalse);
    expect(find.text('Rocket lab'), findsOneWidget);
    final navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    late AccountScope ofRoute;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (context) {
            ofRoute = AccountScope.of(context);
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(ofRoute, same(first));

    await switchAway(tester);
    await start(tester, _second);
    final second = scopeOf(tester);

    expect(first.isDisposed, isTrue);
    expect(second, isNot(same(first)));
    expect(second.accountId, _second);
    expect(find.text('Launch pad'), findsOneWidget);
    expect(find.text('Rocket lab'), findsNothing);
  });

  testWidgets('outside of a session nothing finds a scope', (tester) async {
    await launch(tester);
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    // As in the app, where no stand-in for Rust lends a scope of its own.
    AccountScope.lendsToTests = false;
    addTearDown(() => AccountScope.lendsToTests = true);

    final navigator = tester.state<NavigatorState>(
      find.byType(Navigator).first,
    );
    Object? thrown;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (context) {
            try {
              AccountScope.of(context);
            } on FlutterError catch (error) {
              thrown = error;
            }
            return const SizedBox();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(thrown, isA<FlutterError>());
    expect('$thrown', contains('No AccountScope above'));
  });

  testWidgets('the accounts the login page lists start without a session '
      'around them', (tester) async {
    native.responses['list_accounts'] = {
      'accounts': [
        {
          'id': _second,
          'userId': '@second:localhost',
          'homeserverUrl': 'http://localhost:8008/',
          'displayName': null,
          'avatarUrl': null,
          'avatarPath': null,
          'isActive': false,
          'unreadCount': 0,
          'unreadMentionsCount': 0,
          'needsSignIn': false,
        },
      ],
    };
    native.responses['switch_account'] = null;
    await launch(tester);
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    AccountScope.lendsToTests = false;
    addTearDown(() => AccountScope.lendsToTests = true);

    await tester.ensureVisible(find.text('@second:localhost').first);
    await tester.tap(find.text('@second:localhost').first);
    await tester.pump();

    expect(tester.takeException(), isNull);
    expect(native.argsOf('switch_account'), [
      {'accountId': _second},
    ]);
  });

  testWidgets('an answer for the account switched away from that comes '
      'late changes nothing of the next account', (tester) async {
    await launch(tester);
    final emojiOfFirst = native.held[(_first, 'recent_emoji')] = Completer();
    final typingOfFirst = native.held[(_first, 'all_typing_users')] =
        Completer();
    native.of[(_first, 'all_typing_users')] = [
      _typing('!pad:localhost', 'ghost'),
    ];
    await start(tester, _first);
    final first = scopeOf(tester);
    final profileOfFirst = native.held[(_first, 'account_info')] = Completer();
    final fetching = first.accountInfo.fetch();
    final asked = first.hub.roomMembers('!lab:localhost');
    Object? failure;
    unawaited(asked.then<void>((_) {}, onError: (Object e) => failure = e));

    await switchAway(tester);
    await start(tester, _second);
    final second = scopeOf(tester);
    emojiOfFirst.complete();
    typingOfFirst.complete();
    profileOfFirst.complete();
    await deliver(tester);

    expect(second.emoji.recentEmoji.value, ['🌙']);
    expect(typingIn(second, '!pad:localhost'), isEmpty);
    expect(second.accountInfo.profile?.displayName, isNot('First'));
    expect(find.text('ghost'), findsNothing);
    expect(find.text('Launch pad'), findsOneWidget);
    // Nor does the scope that asked take them any more.
    expect(first.emoji.recentEmoji.value, isEmpty);
    expect(typingIn(first, '!pad:localhost'), isEmpty);
    expect(await fetching, isNull);
    expect(first.accountInfo.profile, isNull);
    expect(
      failure,
      isA<HubException>().having(
        (error) => error.code,
        'code',
        HubErrorCode.sessionEnded,
      ),
    );
  });

  testWidgets('what a session that ended still asks goes to its own '
      'account, and no answer counts', (tester) async {
    await launch(tester);
    await start(tester, _first);
    final first = scopeOf(tester);
    await switchAway(tester);
    await start(tester, _second);
    native.commands.clear();

    await expectLater(
      first.hub.timelineClose('!lab:localhost'),
      throwsA(
        isA<HubException>().having(
          (error) => error.code,
          'code',
          HubErrorCode.sessionEnded,
        ),
      ),
    );

    expect(
      [
        for (final command in native.commands)
          if (command.name == 'timeline_close') command.accountId,
      ],
      [_first],
    );
  });

  testWidgets('a switch ends every subscription of the session', (
    tester,
  ) async {
    await launch(tester);
    // What the app as a whole listens to for as long as it runs starts in
    // part with its first session, such as the reader of the room lists.
    await start(tester, _first);
    await switchAway(tester);
    final betweenSessions = native.eventListenerOrigins;

    await start(tester, _second);
    final second = scopeOf(tester);
    // A part that follows the account from its first use, as its page would.
    second.typing.watch('!pad:localhost');
    final whileRunning = native.eventListenerOrigins;
    expect(whileRunning.length, greaterThan(betweenSessions.length));
    await switchAway(tester);

    expect(native.eventListenerOrigins, unorderedEquals(betweenSessions));

    await start(tester, _first);
    expect(native.eventListenerOrigins, unorderedEquals(whileRunning));
  });

  testWidgets('what the session that ended still hears reaches nobody', (
    tester,
  ) async {
    await launch(tester);
    await start(tester, _first);
    final first = scopeOf(tester);
    final heard = <Object?>[];
    final listening = first.events.recentEmoji.listen(heard.add);
    addTearDown(listening.cancel);
    await switchAway(tester);

    native.emit('recent_emoji', ['👻'], _first);
    await tester.pump();

    expect(heard, isEmpty);
  });

  testWidgets('signing out and in again to the same account starts from '
      'nothing', (tester) async {
    await launch(tester);
    await start(tester, _first);
    final before = scopeOf(tester);
    native.emit('typing_users', _typing('!lab:localhost', 'alice'), _first);
    await tester.pump();
    before.mediaPreviews.reveal(r'$event');
    final draft = before.drafts.attach('!lab:localhost', null);
    await draft.controller.loaded;
    expect(typingIn(before, '!lab:localhost'), ['alice']);
    expect(before.emoji.recentEmoji.value, ['🚀']);
    expect(find.text('Rocket lab'), findsOneWidget);

    native
      ..of[(_first, 'recent_emoji')] = <String>[]
      ..emit('logged_out')
      ..emit('foreground_account', null);
    await tester.pumpAndSettle();
    expect(find.byType(RoomListPage), findsNothing);
    expect(before.isDisposed, isTrue);
    await start(tester, _first, byLogin: true);
    final after = scopeOf(tester);

    expect(after, isNot(same(before)));
    expect(after.accountId, _first);
    expect(typingIn(after, '!lab:localhost'), isEmpty);
    expect(after.emoji.recentEmoji.value, isEmpty);
    expect(
      after.mediaPreviews.shows(
        roomId: '!gone:localhost',
        messageId: r'$event',
        isOwn: false,
      ),
      isFalse,
    );
    expect(after.drafts, isNot(same(before.drafts)));
    expect(after.accountInfo, isNot(same(before.accountInfo)));
    // And what the session before held is gone with it.
    expect(typingIn(before, '!lab:localhost'), isEmpty);
    expect(before.emoji.recentEmoji.value, isEmpty);
  });

  testWidgets('the events of an account that runs behind the one in front '
      'reach nothing of it', (tester) async {
    await launch(tester);
    await start(tester, _first);
    final first = scopeOf(tester);

    native
      ..emit('typing_users', _typing('!lab:localhost', 'mallory'), _second)
      ..emit('recent_emoji', ['🌙', '⭐'], _second)
      ..emit('media_preview_config', {
        'mediaPreviews': 'on',
        'hidesInviteAvatars': false,
      }, _second)
      ..emitRooms([
        roomJson(id: '!pad:localhost', name: 'Launch pad'),
        roomJson(id: '!new:localhost', name: 'Night shift'),
      ], accountId: _second);
    await deliver(tester);

    expect(typingIn(first, '!lab:localhost'), isEmpty);
    expect(first.emoji.recentEmoji.value, ['🚀']);
    expect(first.mediaPreviews.config.value?.mediaPreviews, isNull);
    expect(find.text('Rocket lab'), findsOneWidget);
    expect(find.text('Night shift'), findsNothing);
    expect(find.text('mallory'), findsNothing);

    native.emit('typing_users', _typing('!lab:localhost', 'alice'), _first);
    await deliver(tester);

    expect(typingIn(first, '!lab:localhost'), ['alice']);
  });
}
