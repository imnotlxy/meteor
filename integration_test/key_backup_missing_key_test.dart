import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/widgets/inline_error.dart';

import 'support/scenario.dart';

const _narrow = Size(412, 915);

void main() {
  scenario('a backup made elsewhere is restored here, never replaced', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    homeserver.hideOAuth();

    final app = await scenario.launchApp();
    await app.logInWithPassword(homeserver.url, me);
    await app.tap(find.byTooltip('Settings'));
    final version = await me.createKeyBackup();
    await app.tap(find.text('Encryption'));

    await app.waitFor(
      find.text("This device doesn't have the backup key yet").hitTestable(),
    );
    await app.waitFor(find.text('Restore with recovery key').hitTestable());
    expect(find.text('Enable backup'), findsNothing);
    await app.settle();
    await app.shot('missing-key-wide');
    await app.resize(_narrow);
    await app.shot('missing-key-narrow');
    await app.resize(null);

    await app.enterText(
      find.widgetWithText(TextField, 'Recovery key'),
      'not the recovery key',
    );
    await app.tap(find.widgetWithText(FilledButton, 'Restore'));
    await app.waitFor(find.byType(InlineError));
    expect(find.byType(SnackBar), findsNothing);
    await app.settle();
    await app.shot('wrong-key-wide');

    await app.settings.setThemeMode(ThemeMode.dark);
    await app.settle();
    await app.shot('wrong-key-wide-dark');
    await app.settings.setLanguage(AppLanguage.simplifiedChinese);
    await app.settle();
    expect(
      find.descendant(
        of: find.byType(InlineError),
        matching: find.text('无法使用恢复密钥恢复'),
      ),
      findsOneWidget,
    );
    await app.shot('wrong-key-wide-dark-zh');
    await app.resize(_narrow);
    await app.shot('wrong-key-narrow-dark-zh');
    await app.settings.setThemeMode(ThemeMode.light);
    await app.settle();
    await app.shot('wrong-key-narrow-zh');

    expect(
      homeserver.requests.fromApp(
        method: 'POST',
        pathEnding: '/room_keys/version',
      ),
      isEmpty,
    );
    expect(await me.keyBackupVersion(), version);
  });
}
