import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/knock_requests.dart';
import 'package:meteor/pages/knock_requests/knock_requests_banner.dart';
import 'package:meteor/pages/knock_requests/knock_requests_controller.dart';
import 'package:meteor/pages/knock_requests/knock_requests_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';

const _roomId = '!club:example.org';

const _carol = KnockRequest(
  eventId: r'$carol',
  userId: '@carol:example.org',
  displayName: 'Carol',
  reason: 'A friend sent me',
  canAccept: true,
  canDecline: true,
  canBan: true,
);

const _dave = KnockRequest(
  eventId: r'$dave',
  userId: '@dave:example.org',
  canAccept: true,
);

/// Stands in for Rust: serves the current requests, pushes updates and
/// records the answers.
class _FakeKnocks {
  KnockRequests current;
  final updates = StreamController<KnockRequests>.broadcast();
  final accepted = <String>[];
  final declined = <(String, String?, bool)>[];
  final seen = <List<String>>[];
  Completer<void>? pendingAnswer;
  HubException? failure;

  _FakeKnocks(List<KnockRequest> requests)
    : current = KnockRequests(roomId: _roomId, requests: requests);

  late final source = KnockRequestsSource(
    load: (roomId) async => current,
    updates: () => updates.stream,
    accept: (roomId, userId) async {
      await pendingAnswer?.future;
      final failure = this.failure;
      if (failure != null) throw failure;
      accepted.add(userId);
    },
    decline: (roomId, userId, {reason, ban = false}) async {
      await pendingAnswer?.future;
      final failure = this.failure;
      if (failure != null) throw failure;
      declined.add((userId, reason, ban));
    },
    markSeen: (roomId, userIds) async => seen.add(userIds),
  );

  void push(List<KnockRequest> requests) {
    current = KnockRequests(roomId: _roomId, requests: requests);
    updates.add(current);
  }
}

Widget _app(Widget home) =>
    MaterialApp(localizationsDelegates: appLocalizationsDelegates, home: home);

void main() {
  testWidgets('lists who asks, with their ID and reason', (tester) async {
    final knocks = _FakeKnocks([_carol, _dave]);
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Carol'), findsOneWidget);
    expect(find.text('@carol:example.org'), findsOneWidget);
    expect(find.text('A friend sent me'), findsOneWidget);
    expect(find.text('@dave:example.org'), findsNWidgets(2));
    expect(knocks.seen, [
      ['@carol:example.org', '@dave:example.org'],
    ]);
  });

  testWidgets('offers only the answers the power level allows', (tester) async {
    final knocks = _FakeKnocks([_dave]);
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    expect(find.text('Accept'), findsOneWidget);
    expect(find.text('Decline'), findsNothing);
    expect(find.text('Decline and ban'), findsNothing);

    knocks.push([
      const KnockRequest(
        eventId: r'$dave',
        userId: '@dave:example.org',
        canDecline: true,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('Accept'), findsNothing);
    expect(find.text('Decline'), findsOneWidget);
    expect(find.text('Decline and ban'), findsNothing);

    knocks.push([
      const KnockRequest(eventId: r'$dave', userId: '@dave:example.org'),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('@dave:example.org'), findsNothing);
    expect(find.text('No pending requests to join'), findsOneWidget);
  });

  testWidgets('an accepted request leaves the list at once', (tester) async {
    final knocks = _FakeKnocks([_carol]);
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Accept'));
    await tester.pumpAndSettle();

    expect(knocks.accepted, ['@carol:example.org']);
    expect(find.text('Carol'), findsNothing);
    expect(find.text('No pending requests to join'), findsOneWidget);
  });

  testWidgets('declining takes a reason and can also ban', (tester) async {
    final knocks = _FakeKnocks([_carol]);
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Decline and ban'));
    await tester.pumpAndSettle();
    expect(find.text('Decline and ban Carol?'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('knock-decline-reason')),
      'Spam',
    );
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Decline and ban'),
      ),
    );
    await tester.pumpAndSettle();

    expect(knocks.declined, [('@carol:example.org', 'Spam', true)]);
    expect(find.byType(AlertDialog), findsNothing);
    expect(find.text('Carol'), findsNothing);
  });

  testWidgets('a failed answer is explained in place and keeps the reason', (
    tester,
  ) async {
    final knocks = _FakeKnocks([_carol])
      ..failure = const HubException(
        'M_FORBIDDEN: not allowed',
        code: HubErrorCode.forbidden,
      );
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Decline'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('knock-decline-reason')),
      'Not now',
    );
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Decline'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.textContaining('M_FORBIDDEN'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('Not now'), findsOneWidget);

    knocks.failure = null;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(knocks.declined, [('@carol:example.org', 'Not now', false)]);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets(
    'an answer cut short by the end of the session shows no failure',
    (tester) async {
      final knocks = _FakeKnocks([_carol])
        ..failure = const HubException(
          'Not logged in',
          code: HubErrorCode.sessionEnded,
        );
      await tester.pumpWidget(
        _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Accept'));
      await tester.pumpAndSettle();

      expect(find.text('Carol'), findsOneWidget);
      expect(find.byType(InlineError), findsNothing);
    },
  );

  testWidgets('a request withdrawn meanwhile says it is no longer pending', (
    tester,
  ) async {
    final knocks = _FakeKnocks([_carol])
      ..failure = const HubException('gone', code: HubErrorCode.notFound);
    await tester.pumpWidget(
      _app(KnockRequestsPage(roomId: _roomId, source: knocks.source)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Accept'));
    await tester.pumpAndSettle();

    expect(
      find.text('The request was withdrawn or already answered'),
      findsOneWidget,
    );
  });

  testWidgets('the banner announces unseen requests until dismissed', (
    tester,
  ) async {
    final knocks = _FakeKnocks([
      _carol,
      const KnockRequest(
        eventId: r'$erin',
        userId: '@erin:example.org',
        isSeen: true,
        canAccept: true,
      ),
    ]);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: KnockRequestsBanner(roomId: _roomId, source: knocks.source),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Carol asks to join this room'), findsOneWidget);

    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pumpAndSettle();
    expect(find.text('Carol asks to join this room'), findsNothing);
    expect(knocks.seen, [
      ['@carol:example.org'],
    ]);

    knocks.push([
      _carol,
      _dave,
      const KnockRequest(
        eventId: r'$frank',
        userId: '@frank:example.org',
        canAccept: true,
      ),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('2 people ask to join this room'), findsOneWidget);
  });

  testWidgets('the banner stays hidden for members who cannot answer', (
    tester,
  ) async {
    final knocks = _FakeKnocks([
      const KnockRequest(eventId: r'$carol', userId: '@carol:example.org'),
    ]);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: KnockRequestsBanner(roomId: _roomId, source: knocks.source),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('asks to join'), findsNothing);
  });
}
