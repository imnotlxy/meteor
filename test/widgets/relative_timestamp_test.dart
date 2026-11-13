import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/relative_timestamp.dart';

void main() {
  group('formatRelativeTimestamp', () {
    // In the app the localizations delegates load the date symbols; these
    // tests pump no widget, so they must not rely on an earlier test having
    // pumped one.
    setUpAll(initializeDateFormatting);

    final today = DateTime(2026, 10, 29);
    final en = lookupAppLocalizations(const Locale('en'));
    final zh = lookupAppLocalizations(
      const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    test('formats relative to today in English', () {
      expect(
        formatRelativeTimestamp(DateTime(2026, 10, 29, 9, 5), today, en),
        '09:05',
      );
      expect(
        formatRelativeTimestamp(DateTime(2026, 10, 28), today, en),
        'Yesterday',
      );
      expect(formatRelativeTimestamp(DateTime(2026, 10, 26), today, en), 'Mon');
      expect(formatRelativeTimestamp(DateTime(2026, 3, 7), today, en), '3/7');
      expect(
        formatRelativeTimestamp(DateTime(2025, 3, 7), today, en),
        '3/7/2025',
      );
    });

    test('formats relative to today in Chinese', () {
      expect(formatRelativeTimestamp(DateTime(2026, 10, 28), today, zh), '昨天');
      expect(formatRelativeTimestamp(DateTime(2026, 10, 26), today, zh), '周一');
      expect(
        formatRelativeTimestamp(DateTime(2025, 3, 7), today, zh),
        '2025/3/7',
      );
    });
  });
  testWidgets('a label shown first after a new day reads the new day', (
    tester,
  ) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    CurrentDay.instance.value = today.subtract(const Duration(days: 3));

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: RelativeTimestamp(
          timestamp: today.subtract(const Duration(hours: 12)),
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Yesterday'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
