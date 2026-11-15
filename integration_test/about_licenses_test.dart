import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

void main() {
  scenario('the about page shows the version and every kind of license', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    LicenseRegistry.addLicense(_bundledNotices);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );
    await app.tap(find.byTooltip('Settings'));
    await app.waitFor(find.text('About'));
    await _scrollTo(app, find.byType(Scrollable).last, find.text('About'));
    await app.tap(find.text('About'));
    await app.waitFor(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Version'),
        matching: find.textContaining(RegExp(r'^\d+\.\d+\.\d+')),
      ),
    );
    await app.settle();
    await _shootThemes(app, 'about');

    await app.tap(find.text('Open source licenses'));
    await app.waitFor(find.text('Sounds'));
    await app.waitFor(find.text('Flutter and Dart packages'));
    await app.settle();
    await _shootThemes(app, 'licenses');

    final list = find.byType(Scrollable).last;
    await _scrollTo(app, list, find.text('Rust crates'));
    await _scrollTo(app, list, find.widgetWithText(ListTile, 'gstreamer'));
    expect(find.widgetWithText(ListTile, 'objc2'), findsNothing);
    await app.tap(find.widgetWithText(ListTile, 'gstreamer'));
    await app.waitFor(find.textContaining('Permission is hereby granted'));
    await app.settle();
    await app.shot('license-text');
  });

  scenario('the about page shows the privacy policy', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );
    await app.tap(find.byTooltip('Settings'));
    await app.waitFor(find.text('About'));
    await _scrollTo(app, find.byType(Scrollable).last, find.text('About'));
    await app.tap(find.text('About'));

    await app.tap(find.text('Privacy policy'));
    await app.waitFor(find.text('Summary'));
    await app.settle();
    await _shootThemes(app, 'privacy-policy');

    await _scrollTo(app, find.byType(Scrollable).last, find.text('Contact'));
    await app.settle();
    await app.shot('privacy-policy-end');
  });
}

/// The test binding leaves out the NOTICES Flutter bundles, which the app's
/// own binding adds, so the scenario adds them the way that binding does.
Stream<LicenseEntry> _bundledNotices() async* {
  final compressed = await rootBundle.load('NOTICES.Z');
  final notices = utf8.decode(gzip.decode(compressed.buffer.asUint8List()));
  for (final notice in notices.split('\n${'-' * 80}\n')) {
    final split = notice.indexOf('\n\n');
    if (split < 0) continue;
    yield LicenseEntryWithLineBreaks(
      notice.substring(0, split).split('\n'),
      notice.substring(split + 2),
    );
  }
}

Future<void> _scrollTo(MeteorApp app, Finder list, Finder target) =>
    app.waitUntil(target.describeMatch(Plurality.one), () async {
      if (target.hitTestable().tryEvaluate()) return true;
      await app.scrollUp(list, 600);
      return false;
    });

Future<void> _shootThemes(MeteorApp app, String name) async {
  await app.useTheme(ThemeMode.light, Brightness.light);
  await app.settle();
  await app.shot('$name-light');
  await app.useTheme(ThemeMode.dark, Brightness.dark);
  await app.settle();
  await app.shot('$name-dark');
  await app.useTheme(ThemeMode.light, Brightness.light);
  await app.settle();
}
