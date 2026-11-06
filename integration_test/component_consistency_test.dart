import 'dart:io';

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:material_ui/material_ui.dart';

import 'support/attachment_picking.dart';
import 'support/e2e_environment.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

void main() {
  scenario('menus, badges and sheets follow one pattern', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await friend.createRoom('Other room', invite: [me]).then(me.join);
    await me.join(room);
    await friend.sendText(room, 'Countdown started');

    final picture = File('${E2eEnvironment.outputDir.path}/picture.jpg');
    await picture.writeAsBytes(img.encodeJpg(img.Image(width: 64, height: 64)));
    FileSelectorPlatform.instance = PickedFiles(picture.path);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false, 'themeMode': 'light'},
    );

    await app.waitFor(find.text('Launch window'));
    expect(find.byTooltip('Clear search'), findsNothing);
    await app.enterText(find.byType(SearchBar).first, 'Launch');
    await app.waitFor(find.byTooltip('Clear search'));
    await app.tap(find.byTooltip('Clear search'));
    await app.waitUntil(
      'the clear button to go away with the text',
      () => !find.byTooltip('Clear search').tryEvaluate(),
    );

    await app.tap(find.text('Launch window'));
    await app.waitFor(find.textContaining('Countdown', findRichText: true));
    await app.tap(find.byTooltip('Show menu'));
    await app.waitFor(find.text('Leave room'));
    final button = _rectOf(find.byIcon(Icons.more_vert));
    final firstItem = _rectOf(find.text('Room details').last);
    expect(firstItem.top, greaterThanOrEqualTo(button.bottom));
    await _shootThemes(app, 'room-menu');

    await app.tap(find.text('Leave room'));
    final confirm = find.widgetWithText(FilledButton, 'Leave');
    await app.waitFor(confirm);
    await _routeOpened(app, confirm);
    await _shootThemes(app, 'confirm-dialog');
    await app.tap(find.text('Cancel'));
    await app.waitUntil('the dialog to close', () => !confirm.tryEvaluate());

    await _useTheme(app, ThemeMode.dark, Brightness.dark);
    await app.resize(const Size(412, 915));

    await pickAttachment(app);
    expect(find.byType(BottomSheet), findsOneWidget);
    await _routeOpened(app, find.byType(BottomSheet));
    await app.shot('attachment-sheet-narrow');
  });
}

Rect _rectOf(Finder finder) {
  final box = finder.evaluate().first.renderObject! as RenderBox;
  return box.localToGlobal(Offset.zero) & box.size;
}

Future<void> _routeOpened(MeteorApp app, Finder inRoute) => app.waitUntil(
  'the route to finish opening',
  () => ModalRoute.of(inRoute.evaluate().first)?.animation?.isCompleted ?? true,
);

/// Waits out the theme animation, which never ends for [MeteorApp.settle] on
/// a page with a blinking cursor.
Future<void> _useTheme(
  MeteorApp app,
  ThemeMode mode,
  Brightness brightness,
) async {
  await app.settings.setThemeMode(mode);
  final anywhere = find.byType(Scaffold).first;
  Color? lastSurface;
  await app.waitUntil('the theme to arrive', () {
    final theme = Theme.of(anywhere.evaluate().first);
    final isSteady = theme.colorScheme.surface == lastSurface;
    lastSurface = theme.colorScheme.surface;
    return isSteady && theme.brightness == brightness;
  });
}

Future<void> _shootThemes(MeteorApp app, String name) async {
  await _useTheme(app, ThemeMode.light, Brightness.light);
  await app.shot('$name-light');
  await _useTheme(app, ThemeMode.dark, Brightness.dark);
  await app.shot('$name-dark');
  await _useTheme(app, ThemeMode.light, Brightness.light);
}
