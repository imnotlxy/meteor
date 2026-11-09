import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';

void main() {
  group('HistoryPaginationBackoff', () {
    late DateTime now;
    late HistoryPaginationBackoff backoff;

    setUp(() {
      now = DateTime(2026, 10, 29, 12);
      backoff = HistoryPaginationBackoff(now: () => now);
    });

    test('allows automatic loads until something fails', () {
      expect(backoff.hasFailed, isFalse);
      expect(backoff.allowsAutomaticLoad, isTrue);
    });

    test('holds automatic loads back until the delay expires', () {
      final delay = backoff.recordFailure();

      expect(delay, HistoryPaginationBackoff.initialDelay);
      expect(backoff.hasFailed, isTrue);
      expect(backoff.allowsAutomaticLoad, isFalse);

      now = now.add(delay - const Duration(milliseconds: 1));
      expect(backoff.allowsAutomaticLoad, isFalse);

      now = now.add(const Duration(milliseconds: 1));
      expect(backoff.allowsAutomaticLoad, isTrue);
    });

    test('doubles the delay per consecutive failure up to the cap', () {
      final delays = [for (var i = 0; i < 10; i++) backoff.recordFailure()];

      expect(delays.take(4), const [
        Duration(seconds: 2),
        Duration(seconds: 4),
        Duration(seconds: 8),
        Duration(seconds: 16),
      ]);
      expect(delays.last, HistoryPaginationBackoff.maxDelay);
      expect(
        delays.every((d) => d <= HistoryPaginationBackoff.maxDelay),
        isTrue,
      );
    });

    test('reset clears the failure streak', () {
      backoff
        ..recordFailure()
        ..recordFailure()
        ..reset();

      expect(backoff.hasFailed, isFalse);
      expect(backoff.allowsAutomaticLoad, isTrue);
      expect(backoff.recordFailure(), HistoryPaginationBackoff.initialDelay);
    });
  });

  group('History pagination indicator', () {
    Future<void> pump(WidgetTester tester, Widget child) {
      return tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(body: child),
        ),
      );
    }

    testWidgets('offers a retry after a failed load', (tester) async {
      var retries = 0;
      await pump(
        tester,
        historyPaginationIndicatorForTesting(
          isLoading: false,
          hasFailed: true,
          onRetry: () => retries++,
        ),
      );

      expect(find.textContaining("Couldn't load earlier messages"), findsOne);
      await tester.tap(find.widgetWithText(TextButton, 'Retry'));
      expect(retries, 1);
    });

    testWidgets('shows a spinner instead while retrying', (tester) async {
      await pump(
        tester,
        historyPaginationIndicatorForTesting(
          isLoading: true,
          hasFailed: true,
          onRetry: () {},
        ),
      );

      expect(find.byType(CircularProgressIndicator), findsOne);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('shows the start marker when nothing failed', (tester) async {
      await pump(
        tester,
        historyPaginationIndicatorForTesting(
          isLoading: false,
          hasFailed: false,
          onRetry: () {},
        ),
      );

      expect(find.text('Beginning of room'), findsOne);
      expect(find.byType(TextButton), findsNothing);
    });

    testWidgets('timeline failure state retries opening', (tester) async {
      var retries = 0;
      await pump(
        tester,
        timelineUnavailableForTesting(onRetry: () => retries++),
      );

      expect(find.text("Couldn't load messages"), findsOne);
      await tester.tap(find.widgetWithText(TextButton, 'Retry'));
      expect(retries, 1);
    });
  });
}
