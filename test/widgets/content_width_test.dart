import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/new_chat/new_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/content_width.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

void main() {
  Future<void> pumpAt(WidgetTester tester, double width, Widget body) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: body)));
  }

  const content = Key('content');

  group('ContentWidth', () {
    testWidgets('caps and centers its content in a wide window', (
      tester,
    ) async {
      await pumpAt(
        tester,
        1600,
        const ContentWidth(child: SizedBox(key: content, height: 40)),
      );

      final rect = tester.getRect(find.byKey(content));
      expect(rect.width, kMaxContentWidth);
      expect(rect.center.dx, 800);
    });

    testWidgets('fills a narrow window', (tester) async {
      await pumpAt(
        tester,
        500,
        const ContentWidth(child: SizedBox(key: content, height: 40)),
      );

      expect(tester.getRect(find.byKey(content)).width, 500);
    });
  });

  group('ContentWidthPadding', () {
    Widget list() => ContentWidthPadding(
      padding: const EdgeInsets.all(16),
      builder: (context, padding) => ListView(
        padding: padding,
        children: const [SizedBox(key: content, height: 40)],
      ),
    );

    testWidgets('keeps the view full width and its content capped', (
      tester,
    ) async {
      await pumpAt(tester, 1600, list());

      expect(tester.getRect(find.byType(ListView)).width, 1600);
      final rect = tester.getRect(find.byKey(content));
      expect(rect.width, kMaxContentWidth);
      expect(rect.center.dx, 800);
    });

    testWidgets('keeps its own padding in a narrow window', (tester) async {
      await pumpAt(tester, 500, list());

      final rect = tester.getRect(find.byKey(content));
      expect(rect.left, 16);
      expect(rect.width, 500 - 32);
    });
  });

  testWidgets('the new room form stays readable in a wide window', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = FakeNative();
    addTearDown(() => MeteorNative.instanceForTesting = null);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await pumpAt(
      tester,
      1600,
      AppSettingsScope(
        controller: settings,
        child: Localizations(
          locale: const Locale('en'),
          delegates: appLocalizationsDelegates,
          child: const NewRoomPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final field = tester.getRect(find.byType(TextField).first);
    expect(field.width, lessThanOrEqualTo(kMaxContentWidth));
    expect(field.center.dx, 800);
  });
}
