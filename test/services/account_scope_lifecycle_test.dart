import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/user_presence.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/room_list/sync_status_title.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/models/generated/drafts.g.dart';
import 'package:meteor/services/link_previews.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/room_member_profiles.dart';

import '../support/app_harness.dart';
import '../support/builders.dart';
import '../support/fake_native.dart';

const _account = 'a';
const _room = '!lab:localhost';
const _ada = '@ada:localhost';

Map<String, Object?> _transfer(String id) => {
  'id': id,
  'direction': 'download',
  'roomId': _room,
  'transactionId': null,
  'mediaSource': 'mxc://localhost/$id',
  'fileName': '$id.pdf',
  'phase': 'completed',
  'transferredBytes': 2,
  'totalBytes': 2,
  'failure': null,
  'errorMessage': null,
  'retriesAutomatically': false,
  'canCancel': false,
  'canRetry': false,
};

const _online = {
  'userId': _ada,
  'presence': 'online',
  'lastActiveMillis': null,
  'currentlyActive': true,
  'statusMsg': null,
};

const _typing = {
  'roomId': _room,
  'users': [
    {'userId': _ada, 'displayName': 'Ada'},
  ],
};

/// What a session holds of its account is its own from the first moment to
/// the last: it starts with what Rust already had, whatever was emitted
/// before there was anyone to hear it, and leaves nothing running.
void main() {
  late FakeNative native;

  setUp(() {
    native = FakeNative(
      responses: {
        'recent_emoji': ['🚀'],
        'media_preview_config': {
          'mediaPreviews': 'on',
          'hidesInviteAvatars': false,
        },
        'transfer_list': [_transfer('report')],
        'all_typing_users': [_typing],
        'user_presences': [_online],
        'sync_state': {'state': 'idle'},
        // No files are read here: the backgrounds stay plain.
        'chat_background_dir': commandFailure('none', 'notFound'),
      },
    );
    MeteorNative.instanceForTesting = native;
    native.emit('foreground_account', _account);
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  group('what Rust emitted before the session had a scope', () {
    /// As when Rust starts what runs of an account before it says that the
    /// account is signed in: everything is emitted once, to nobody.
    Future<AccountScope> startAfterEverythingWasEmitted() async {
      native
        ..emitRooms([
          roomJson(id: _room, name: 'Rocket lab', showsMediaPreviews: false),
          roomJson(id: '!pad:localhost', name: 'Launch pad'),
        ], accountId: _account)
        ..emit('recent_emoji', ['🚀'], _account)
        ..emit('media_preview_config', {
          'mediaPreviews': 'on',
          'hidesInviteAvatars': false,
        }, _account)
        ..emit('typing_users', _typing, _account)
        ..emit('transfer_updated', _transfer('report'), _account)
        ..emit('presence_changed', [_online], _account);
      await pumpEventQueue();
      final scope = AccountScope(_account)..start();
      addTearDown(scope.dispose);
      await pumpEventQueue();
      return scope;
    }

    test('a room that hides its media hides it, though the account shows '
        'media elsewhere', () async {
      final scope = await startAfterEverythingWasEmitted();

      expect(scope.mediaPreviews.showsIn(_room), isFalse);
      expect(scope.mediaPreviews.showsIn('!pad:localhost'), isTrue);
      expect(
        scope.mediaPreviews.shows(
          roomId: _room,
          messageId: r'$m',
          isOwn: false,
        ),
        isFalse,
      );
    });

    test('the settings of the account, its emoji, its transfers and who '
        'types are there', () async {
      final scope = await startAfterEverythingWasEmitted();

      expect(scope.mediaPreviews.config.value, isNotNull);
      expect(scope.emoji.recentEmoji.value, ['🚀']);
      expect(scope.transfers.transfers.single.id, 'report');
      expect(scope.typing.watch(_room).value.single.displayName, 'Ada');
    });

    test('someone who is online shows as online once looked at', () async {
      final scope = await startAfterEverythingWasEmitted();
      final ada = scope.presence.watch(_ada);
      void noop() {}
      ada.addListener(noop);
      await pumpEventQueue();

      expect(ada.value.state, PresenceState.online);
      ada.removeListener(noop);
    });

    test('a later change of a room still counts over what was read at the '
        'start', () async {
      final scope = await startAfterEverythingWasEmitted();

      native.emitRoom(roomJson(id: _room, name: 'Rocket lab'), _account);
      await pumpEventQueue();

      expect(scope.mediaPreviews.showsIn(_room), isTrue);
    });
  });

  // A widget test fails by itself when a timer is still pending at its end,
  // which is how these tell that nothing of a scope goes on.
  group('a scope that was started, used and disposed', () {
    testWidgets('listens to nothing any more and leaves no timer, with '
        'every store and part made', (tester) async {
      // Whoever first reads a room list starts what follows the lists of
      // every account for as long as the app runs, which is nobody's to end.
      const AccountHub(_account).roomList();
      final before = native.eventListenerOrigins;
      final scope = AccountScope(_account)..start();
      await tester.pumpWidget(
        testApp(
          home: AccountScopeProvider(
            scope: scope,
            child: const Scaffold(body: SyncStatusTitle()),
          ),
        ),
      );
      scope
        ..accountInfo
        ..presence
        ..typing
        ..emoji
        ..mediaPreviews
        ..chatBackgrounds
        ..transfers
        ..downloads
        ..drafts
        ..part(ImagePackStore.of)
        ..part(SpoilerReveals.of)
        ..part(ExpandedDetails.of)
        ..part(LinkPreviews.of);
      final profiles = RoomMemberProfileStore.acquire(scope, _room);
      final draft = scope.drafts.attach(_room, null);
      await tester.pump();
      expect(native.eventListenerCount, greaterThan(before.length));

      // Each of these leaves a timer running in a session that goes on.
      native.emit('sync_state', {'state': 'connecting'}, _account);
      draft.controller.updateShown(const ComposerDraft(plainText: 'unsent'));
      await tester.pump();

      scope.dispose();
      profiles.release();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();

      expect(native.eventListenerOrigins, before);
    });

    testWidgets('no longer moves the sync title it was showing, which the '
        'next session shows from the start', (tester) async {
      final first = AccountScope(_account)..start();
      Widget titleOf(AccountScope scope) => testApp(
        locale: const Locale('en'),
        home: AccountScopeProvider(
          scope: scope,
          child: const Scaffold(body: SyncStatusTitle()),
        ),
      );
      await tester.pumpWidget(titleOf(first));
      await tester.pump();
      native.emit('sync_state', {'state': 'connecting'}, _account);
      await tester.pump(const Duration(milliseconds: 100));

      // Within the time a title waits before it says "Connecting…".
      first.dispose();
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Connecting…'), findsNothing);

      final second = AccountScope(_account)..start();
      addTearDown(second.dispose);
      await tester.pumpWidget(titleOf(second));
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('Connecting…'), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  });
}
