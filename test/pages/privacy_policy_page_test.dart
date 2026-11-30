import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/privacy_policy_page.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

/// The system's way of opening a page, which says where each one went.
class _Browser extends UrlLauncherPlatform {
  final opened = <(String, PreferredLaunchMode)>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add((url, options.mode));
    return true;
  }
}

Future<void> _pump(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(600, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      locale: const Locale('en'),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: home,
    ),
  );
}

void main() {
  // The bundle keeps the loaded policy as a future of this test's fake clock,
  // which a later test awaiting it would wait on forever.
  tearDown(() => rootBundle.evict(privacyPolicyAsset));

  testWidgets('shows every section of the bundled PRIVACY.md', (tester) async {
    final policy = File(privacyPolicyAsset).readAsStringSync();
    expect(
      await rootBundle.loadString(privacyPolicyAsset),
      policy,
      reason: 'the page shows the policy kept in the repository',
    );
    final sections = [
      for (final line in policy.split('\n'))
        if (line.startsWith('## ')) line.substring(3).trim(),
    ];
    expect(sections, isNotEmpty);

    await _pump(tester, const PrivacyPolicyPage());
    await tester.runAsync(() => rootBundle.loadString(privacyPolicyAsset));
    await tester.pumpAndSettle();

    expect(find.widgetWithText(AppBar, 'Privacy policy'), findsOneWidget);
    expect(find.text('Privacy Policy'), findsNothing);
    final list = find.byType(Scrollable).last;
    for (final section in sections) {
      await tester.scrollUntilVisible(
        find.text(section),
        300,
        scrollable: list,
        maxScrolls: 200,
      );
    }
  });

  group('the document view', () {
    late _Browser browser;
    late UrlLauncherPlatform platformBrowser;

    setUp(() {
      platformBrowser = UrlLauncherPlatform.instance;
      browser = _Browser();
      UrlLauncherPlatform.instance = browser;
    });
    tearDown(() => UrlLauncherPlatform.instance = platformBrowser);

    Future<void> render(WidgetTester tester, String markdown) => _pump(
      tester,
      Scaffold(body: MarkdownDocumentView(nodes: parsePolicy(markdown))),
    );

    testWidgets('leaves out the title and keeps the headings below it', (
      tester,
    ) async {
      await render(tester, '# Title\n\n## Section\n\nText.\n');

      expect(find.text('Title'), findsNothing);
      expect(find.text('Section'), findsOneWidget);
      expect(find.text('Text.'), findsOneWidget);
      expect(
        tester.getSemantics(find.text('Section')),
        matchesSemantics(isHeader: true, label: 'Section'),
      );
    });

    testWidgets('marks list items and keeps nested lists', (tester) async {
      await render(
        tester,
        '- **First** item\n  - nested *item*\n- second\n\n1. one\n2. two\n',
      );

      expect(find.text('First item'), findsOneWidget);
      expect(find.text('nested item'), findsOneWidget);
      expect(find.text('second'), findsOneWidget);
      expect(find.text('•'), findsNWidgets(3));
      expect(find.text('1.'), findsOneWidget);
      expect(find.text('2.'), findsOneWidget);
    });

    testWidgets('opens links in the browser', (tester) async {
      await render(
        tester,
        'Read [the spec](https://spec.matrix.org/) or [nothing](#none).\n',
      );

      // A tap waits out the double tap of the selection area around it.
      await tester.tapOnText(find.textRange.ofSubstring('the spec'));
      await tester.pump(kDoubleTapTimeout * 2);
      await tester.tapOnText(find.textRange.ofSubstring('nothing'));
      await tester.pump(kDoubleTapTimeout * 2);

      expect(browser.opened, [
        ('https://spec.matrix.org/', PreferredLaunchMode.externalApplication),
      ]);
    });
  });
}
