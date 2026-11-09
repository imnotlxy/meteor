import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/discover_page.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/services/native/hub.dart';

const _club = DiscoverRoomEntry(
  roomId: '!club:example.org',
  name: 'Book Club',
  alias: '#club:example.org',
  joinRule: SpaceJoinRule.knock,
  joinAction: SpaceJoinAction.knock,
);

void main() {
  late StreamController<OwnMembershipChange> changes;
  late List<(String, String?, SpaceJoinAction)> knocks;
  late List<String> retracted;
  HubException? knockFailure;

  setUp(() {
    changes = StreamController.broadcast();
    knocks = [];
    retracted = [];
    knockFailure = null;
  });

  tearDown(() => changes.close());

  Future<KnockOutcome> knock(
    String roomIdOrAlias, {
    List<String> via = const [],
    String? reason,
    SpaceJoinAction joinAction = SpaceJoinAction.knock,
  }) async {
    final failure = knockFailure;
    if (failure != null) throw failure;
    knocks.add((roomIdOrAlias, reason, joinAction));
    return KnockOutcome(
      roomId: _club.roomId,
      outcome: JoinSpaceRoomOutcome.knocked,
    );
  }

  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: DiscoverPage(
          discoverRooms: ({
            required String homeserver,
            required String query,
            required bool spacesOnly,
            CommandCancellation? cancellation,
          }) async => [_club],
          lookupRoomAddress: (query) async => null,
          knockRoom: knock,
          ownKnocks: () => OwnKnocks(
            changes: changes.stream,
            retract: (roomId) async => retracted.add(roomId),
          ),
          previewRoom: (roomIdOrAlias, {via = const []}) async =>
              const RoomPreview(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> openPreview(WidgetTester tester) async {
    await tester.tap(find.widgetWithText(ListTile, 'Book Club'));
    await tester.pumpAndSettle();
  }

  Future<void> closePreview(WidgetTester tester) async {
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
  }

  /// Asks from the room's preview, which stays open with the request's
  /// progress.
  Future<void> askToJoin(WidgetTester tester, {String reason = ''}) async {
    await openPreview(tester);
    await tester.tap(find.text('Ask to join'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('knock-reason')), reason);
    await tester.tap(find.text('Send request'));
    await tester.pumpAndSettle();
  }

  Finder inPreview(Finder finder) =>
      find.descendant(of: find.byType(BottomSheet), matching: finder);

  void membership(SpaceRoomMembership membership) => changes.add(
    OwnMembershipChange(roomId: _club.roomId, membership: membership),
  );

  testWidgets('asking to join sends the reason and waits for an answer', (
    tester,
  ) async {
    await pumpPage(tester);
    await askToJoin(tester, reason: 'I love books');

    expect(knocks, [
      ('#club:example.org', 'I love books', SpaceJoinAction.knock),
    ]);
    expect(
      inPreview(find.text('Request sent, waiting for approval')),
      findsOneWidget,
    );
    expect(inPreview(find.text('Withdraw')), findsOneWidget);

    await closePreview(tester);
    expect(find.text('Request sent, waiting for approval'), findsOneWidget);
    expect(find.text('Withdraw'), findsOneWidget);
  });

  testWidgets('an accepted request offers joining', (tester) async {
    await pumpPage(tester);
    await askToJoin(tester);

    await closePreview(tester);
    membership(SpaceRoomMembership.invited);
    await tester.pumpAndSettle();

    expect(find.text('Your request was accepted'), findsOneWidget);
    await openPreview(tester);
    expect(inPreview(find.text('Accept invite')), findsOneWidget);
  });

  testWidgets('a declined request can be sent again', (tester) async {
    await pumpPage(tester);
    await askToJoin(tester);

    await closePreview(tester);
    membership(SpaceRoomMembership.left);
    await tester.pumpAndSettle();

    expect(find.text('Your request was declined'), findsOneWidget);
    await openPreview(tester);
    expect(inPreview(find.text('Ask again')), findsOneWidget);
  });

  testWidgets('a ban leaves no way to ask again', (tester) async {
    await pumpPage(tester);
    await askToJoin(tester);

    await closePreview(tester);
    membership(SpaceRoomMembership.banned);
    await tester.pumpAndSettle();

    expect(find.text('You are banned from this room'), findsOneWidget);
    await openPreview(tester);
    final join = tester.widget<FilledButton>(
      inPreview(find.widgetWithText(FilledButton, 'Join')),
    );
    expect(join.onPressed, isNull);
  });

  testWidgets('withdrawing goes back to asking, not to "declined"', (
    tester,
  ) async {
    await pumpPage(tester);
    await askToJoin(tester);
    await closePreview(tester);

    await tester.tap(find.text('Withdraw'));
    await tester.pumpAndSettle();
    membership(SpaceRoomMembership.left);
    await tester.pumpAndSettle();

    expect(retracted, ['!club:example.org']);
    expect(find.text('Your request was declined'), findsNothing);
    await openPreview(tester);
    expect(inPreview(find.text('Ask to join')), findsOneWidget);
  });

  testWidgets('a failed request is explained in the dialog', (tester) async {
    knockFailure = const HubException(
      'M_FORBIDDEN: You are not allowed to knock',
      code: HubErrorCode.forbidden,
    );
    await pumpPage(tester);
    await askToJoin(tester);

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('M_FORBIDDEN'), findsNothing);
    expect(find.textContaining('Could not ask to join'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
  });

  testWidgets('leaving a room joined after a request is no decline', (
    tester,
  ) async {
    await pumpPage(tester);
    await askToJoin(tester);
    await closePreview(tester);

    membership(SpaceRoomMembership.joined);
    await tester.pumpAndSettle();
    membership(SpaceRoomMembership.left);
    await tester.pumpAndSettle();

    expect(find.text('Your request was declined'), findsNothing);
    await openPreview(tester);
    expect(inPreview(find.text('Ask to join')), findsOneWidget);
  });

  group('OwnKnocks without a request sent from the page', () {
    DiscoverRoomEntry listedAs(SpaceRoomMembership membership) =>
        DiscoverRoomEntry(
          roomId: _club.roomId,
          name: _club.name,
          alias: _club.alias,
          joinRule: SpaceJoinRule.knock,
          joinAction: SpaceJoinAction.knock,
          membership: membership,
        );

    test('an invite already there when the page opens is joined, '
        'not asked for again', () {
      final ownKnocks = OwnKnocks(changes: changes.stream);
      addTearDown(ownKnocks.dispose);
      expect(
        ownKnocks.statusOf(listedAs(SpaceRoomMembership.invited)),
        OwnKnockStatus.invited,
      );
    });

    test('a room listed as knocked, joined elsewhere and then left '
        'is no decline', () async {
      final ownKnocks = OwnKnocks(changes: changes.stream);
      addTearDown(ownKnocks.dispose);
      final room = listedAs(SpaceRoomMembership.knocked);
      changes.add(
        OwnMembershipChange(
          roomId: _club.roomId,
          membership: SpaceRoomMembership.joined,
        ),
      );
      changes.add(
        OwnMembershipChange(
          roomId: _club.roomId,
          membership: SpaceRoomMembership.left,
        ),
      );
      await pumpEventQueue();
      expect(ownKnocks.statusOf(room), OwnKnockStatus.none);
    });
  });
}
