import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

void main() {
  scenario('settings pages group rows the same way', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Launch window', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'notificationsEnabled': false},
    );

    await app.tap(find.byTooltip('Settings'));

    await app.tap(find.text('Encryption'));
    await app.waitFor(find.text('Danger zone'));
    await app.settle();
    expect(find.byType(Divider), findsNothing);
    await _shootThemes(app, 'encryption');
    await app.resize(const Size(400, 800));
    await app.settle();
    await app.shot('encryption-narrow');
    await app.resize(const Size(1280, 720));
    await app.settle();
    await _goBack(app);

    await app.tap(find.text('Devices'));
    await app.waitFor(find.text('This device'));
    await app.settle();
    expect(find.byType(Divider), findsNothing);
    await _shootThemes(app, 'devices');
    await _goBack(app);

    await app.tap(find.text('Blocked users'));
    await app.waitFor(find.text('No blocked users'));
    await app.settle();
    final emptyIcon = find.byIcon(Icons.person_off_outlined).evaluate().single;
    expect((emptyIcon.widget as Icon).size, 48);
    await _shootThemes(app, 'blocked-users-empty');
    await _goBack(app);

    await app.tap(find.text('Account').last);
    await app.waitFor(find.text('Change password'));
    await app.settle();
    expect(find.byType(Card), findsNothing);
    await _shootThemes(app, 'account');
    await _goBack(app);

    await _goBack(app);
    await app.tap(find.text('Launch window'));
    await app.tap(find.text('Launch window').last);
    await app.waitFor(find.text('Members'));
    await app.settle();
    expect(_sitOnOneCard('Members', 'Media'), isTrue);
    await _shootThemes(app, 'room-details');
  });
}

/// Whether both rows share a card rather than having one each.
bool _sitOnOneCard(String first, String second) {
  Element card(String text) => find
      .ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Material && widget.clipBehavior == Clip.antiAlias,
        ),
      )
      .evaluate()
      .last;
  return card(first) == card(second);
}

Future<void> _goBack(MeteorApp app) async {
  await app.tap(find.byTooltip('Back').last);
  await app.settle();
}

Future<void> _shootThemes(MeteorApp app, String name) async {
  await app.settings.setThemeMode(ThemeMode.light);
  await app.settle();
  await app.shot('$name-light');
  await app.settings.setThemeMode(ThemeMode.dark);
  await app.settle();
  await app.shot('$name-dark');
  await app.settings.setThemeMode(ThemeMode.light);
  await app.settle();
}
