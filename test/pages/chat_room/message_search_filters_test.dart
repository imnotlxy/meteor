import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_search_filter.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/pages/chat_room/message_search.dart';

import '../../support/silent_native.dart';
import '../../support/test_settings.dart';

const _roomId = '!search:test';

RoomMember _member(
  String name, {
  RoomMemberMembership membership = RoomMemberMembership.joined,
}) => RoomMember(
  userId: '@${name.toLowerCase()}:test',
  displayName: name,
  membership: membership,
  role: RoomMemberRole.user,
  isCurrentUser: false,
);

final _members = [
  _member('Alice'),
  _member('Bob'),
  _member('Carol', membership: RoomMemberMembership.left),
  _member('Dave', membership: RoomMemberMembership.invited),
];

ChatMessage _message(String id, String body) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: '@alice:test',
  senderName: 'Alice',
  body: body,
  timestamp: DateTime(2025, 10, 1),
);

class _SearchRequest {
  final String query;
  final MessageSearchFilter filter;
  final String? anchorMessageId;
  final Completer<MessageSearchPage> page = Completer();

  _SearchRequest(this.query, this.filter, this.anchorMessageId);

  void answer(List<ChatMessage> messages, {bool reachedStart = true}) =>
      page.complete(
        MessageSearchPage(messages: messages, reachedStart: reachedStart),
      );
}

/// Drives a [RoomMessageSearchPage] whose searches the test answers.
class _Harness {
  final requests = <_SearchRequest>[];
  final cancelledRooms = <String>[];
  final picked = <ChatMessage?>[];
  Future<bool> Function(ChatMessage message)? prepareResult;

  Future<MessageSearchPage> search({
    required String roomId,
    required String query,
    required MessageSearchFilter filter,
    String? anchorMessageId,
    required int limit,
    required int searchBackwardsLimit,
    bool useServerSearch = false,
    bool useLocalIndex = false,
    String? serverNextBatch,
  }) {
    final request = _SearchRequest(query, filter, anchorMessageId);
    requests.add(request);
    return request.page.future;
  }

  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1000, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async => picked.add(
                await Navigator.of(context).push<ChatMessage>(
                  MaterialPageRoute(
                    builder: (context) => RoomMessageSearchPage(
                      roomId: _roomId,
                      searchMessages: search,
                      cancelSearch: (roomId) async =>
                          cancelledRooms.add(roomId),
                      loadMembers: (roomId) async => _members,
                      prepareResult: prepareResult,
                    ),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await _settle(tester);
  }
}

Future<void> _pickKinds(WidgetTester tester, List<String> labels) async {
  await tester.tap(find.text('Type'));
  await _settle(tester);
  for (final label in labels) {
    await tester.tap(find.widgetWithText(CheckboxMenuButton, label));
    await _settle(tester);
  }
  await tester.tapAt(const Offset(500, 650));
  await _settle(tester);
}

/// Lets animations finish; a search still in flight spins forever, so
/// `pumpAndSettle` would not return.
Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Finder _chip(String label) => find.widgetWithText(FilterChip, label);

void main() {
  useSilentNative();
  test('the filter covers whole local days, the last one included', () {
    final filter = MessageSearchFilter(
      senders: const [
        RoomMemberProfile(userId: '@bob:test', displayName: 'Bob'),
        RoomMemberProfile(userId: '@alice:test', displayName: 'Alice'),
      ],
      firstDay: DateTime(2025, 3, 1, 15),
      lastDay: DateTime(2025, 3, 4),
      kinds: const {MessageContentKind.video, MessageContentKind.image},
    );

    expect(filter.toJson(), {
      'senderIds': ['@bob:test', '@alice:test'],
      'fromMillis': DateTime(2025, 3, 1).millisecondsSinceEpoch,
      'untilMillis': DateTime(2025, 3, 5).millisecondsSinceEpoch,
      'kinds': ['image', 'video'],
    });
    expect(MessageSearchFilter.none.toJson(), {
      'senderIds': <String>[],
      'kinds': <String>[],
    });
    expect(MessageSearchFilter.none.isEmpty, isTrue);
  });

  testWidgets('a type filter alone searches and shows what it is set to', (
    tester,
  ) async {
    final harness = _Harness();
    await harness.open(tester);
    expect(find.text('Clear filters'), findsNothing);

    await _pickKinds(tester, ['Images', 'Videos']);

    expect(harness.requests, hasLength(2), reason: 'one search per change');
    final request = harness.requests.last;
    expect(request.query, isEmpty);
    expect(request.filter.kinds, {
      MessageContentKind.image,
      MessageContentKind.video,
    });
    expect(_chip('Images +1'), findsOneWidget);
    expect(tester.widget<FilterChip>(_chip('Images +1')).selected, isTrue);
    expect(find.text('Clear filters'), findsOneWidget);

    request.answer([_message('photo', 'holiday.png')]);
    await _settle(tester);
    expect(find.text('holiday.png', findRichText: true), findsOneWidget);
  });

  testWidgets('senders are picked from searchable room members', (
    tester,
  ) async {
    final harness = _Harness();
    await harness.open(tester);

    await tester.tap(find.text('Sender'));
    await _settle(tester);
    expect(find.widgetWithText(CheckboxListTile, 'Alice'), findsOneWidget);
    expect(find.widgetWithText(CheckboxListTile, 'Carol'), findsOneWidget);
    expect(
      find.widgetWithText(CheckboxListTile, 'Dave'),
      findsNothing,
      reason: 'an invited member has sent nothing yet',
    );

    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'ca',
    );
    await _settle(tester);
    expect(find.widgetWithText(CheckboxListTile, 'Alice'), findsNothing);
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Carol'));
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'bob',
    );
    await _settle(tester);
    await tester.tap(find.widgetWithText(CheckboxListTile, 'Bob'));
    await tester.tap(find.text('Apply'));
    await _settle(tester);

    expect([
      for (final sender in harness.requests.single.filter.senders)
        sender.userId,
    ], unorderedEquals(['@carol:test', '@bob:test']));
    expect(find.byType(AlertDialog), findsNothing);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is FilterChip &&
            widget.selected &&
            find
                .descendant(
                  of: find.byWidget(widget),
                  matching: find.textContaining('+1'),
                )
                .evaluate()
                .isNotEmpty,
      ),
      findsOneWidget,
    );
  });

  testWidgets('a date range is picked, shown and sent as whole days', (
    tester,
  ) async {
    final harness = _Harness();
    await harness.open(tester);

    await tester.tap(find.text('Date'));
    await _settle(tester);
    await tester.tap(find.byIcon(Icons.edit_outlined));
    await _settle(tester);
    final fields = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.at(0), '10/01/2025');
    await tester.enterText(fields.at(1), '10/05/2025');
    await tester.tap(find.text('OK'));
    await _settle(tester);

    final filter = harness.requests.single.filter;
    expect(filter.firstDay, DateTime(2025, 10, 1));
    expect(filter.lastDay, DateTime(2025, 10, 5));
    expect(_chip('Oct 1, 2025 – Oct 5, 2025'), findsOneWidget);
  });

  testWidgets('pages keep the same query and filter', (tester) async {
    final harness = _Harness();
    await harness.open(tester);
    await tester.enterText(find.byType(TextField), 'report');
    await _pickKinds(tester, ['Files']);

    harness.requests.last.answer([
      for (var i = 0; i < 25; i++) _message('file$i', 'report $i.pdf'),
    ], reachedStart: false);
    await _settle(tester);
    final firstPageRequests = harness.requests.length;
    await tester.drag(find.byType(ListView), const Offset(0, -5000));
    await _settle(tester);

    final nextPage = harness.requests.last;
    expect(harness.requests, hasLength(firstPageRequests + 1));
    expect(nextPage.query, 'report');
    expect(nextPage.filter.kinds, {MessageContentKind.file});
    expect(nextPage.anchorMessageId, 'file24');
  });

  testWidgets('clearing filters goes back to a plain search', (tester) async {
    final harness = _Harness();
    await harness.open(tester);
    await _pickKinds(tester, ['Text']);
    harness.requests.last.answer([_message('a', 'hello')]);
    await _settle(tester);

    await tester.tap(find.text('Clear filters'));
    await _settle(tester);
    expect(find.text('Clear filters'), findsNothing);
    expect(_chip('Type'), findsOneWidget);
    expect(find.text('hello', findRichText: true), findsNothing);
    expect(harness.requests, hasLength(1), reason: 'nothing left to search');
    expect(
      find.text('Type a keyword, or filter by sender, date or type'),
      findsOneWidget,
    );

    await tester.enterText(find.byType(TextField), 'hello');
    await _settle(tester);
    expect(harness.requests.last.query, 'hello');
    expect(harness.requests.last.filter.isEmpty, isTrue);
  });

  testWidgets('one filter is removed from its own chip', (tester) async {
    final harness = _Harness();
    await harness.open(tester);
    await tester.enterText(find.byType(TextField), 'hello');
    await _pickKinds(tester, ['Text']);

    await tester.tap(find.byTooltip('Remove filter'));
    await _settle(tester);

    expect(harness.requests.last.query, 'hello');
    expect(harness.requests.last.filter.isEmpty, isTrue);
    expect(_chip('Type'), findsOneWidget);
  });

  testWidgets('results of a superseded filter are never shown', (tester) async {
    final harness = _Harness();
    await harness.open(tester);
    await tester.enterText(find.byType(TextField), 'meteor');
    await tester.pump(const Duration(milliseconds: 300));
    final stale = harness.requests.single;

    await _pickKinds(tester, ['Images']);
    final fresh = harness.requests.last;
    expect(harness.requests, hasLength(2));
    expect(harness.cancelledRooms, [_roomId]);

    stale.answer([_message('stale', 'meteor stale')]);
    await _settle(tester);
    expect(find.text('meteor stale', findRichText: true), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);

    fresh.answer([_message('fresh', 'meteor fresh')]);
    await _settle(tester);
    expect(find.text('meteor fresh', findRichText: true), findsOneWidget);
    expect(find.text('meteor stale', findRichText: true), findsNothing);
  });

  testWidgets('an unavailable result is marked in place, the page stays', (
    tester,
  ) async {
    final harness = _Harness()..prepareResult = (message) async => false;
    await harness.open(tester);
    await tester.enterText(find.byType(TextField), 'gone');
    await tester.pump(const Duration(milliseconds: 300));
    harness.requests.single.answer([_message('gone', 'gone message')]);
    await _settle(tester);

    await tester.tap(find.text('gone message', findRichText: true));
    await _settle(tester);

    expect(harness.picked, isEmpty);
    expect(find.byType(RoomMessageSearchPage), findsOneWidget);
    expect(find.text('This message is no longer available'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('an available result closes the page with it', (tester) async {
    final prepared = <String>[];
    final harness = _Harness()
      ..prepareResult = (message) async {
        prepared.add(message.id);
        return true;
      };
    await harness.open(tester);
    await tester.enterText(find.byType(TextField), 'here');
    await tester.pump(const Duration(milliseconds: 300));
    harness.requests.single.answer([_message('here', 'here message')]);
    await _settle(tester);

    await tester.tap(find.text('here message', findRichText: true));
    await _settle(tester);

    expect(prepared, ['here']);
    expect(harness.picked.single?.id, 'here');
    expect(find.byType(RoomMessageSearchPage), findsNothing);
  });
}
