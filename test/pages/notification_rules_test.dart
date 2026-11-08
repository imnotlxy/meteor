import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/notification_defaults.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

Map<String, Object?> _defaults({
  String direct = 'allMessages',
  String group = 'allMessages',
  bool? roomMentions = true,
  bool? invites = true,
  bool? calls = true,
}) => {
  'directChats': direct,
  'groupChats': group,
  'roomMentions': roomMentions,
  'invites': invites,
  'calls': calls,
};

const _failure = NativeCommandResult(
  ok: false,
  error: 'push rules unavailable',
  json: null,
  bytes: null,
  errorCode: 'network',
);

/// Checks the account's notification rules on the notifications settings
/// page against a fake native layer.
void main() {
  late FakeNative native;

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(
    WidgetTester tester,
    Map<String, Object?> responses,
  ) async {
    native = FakeNative(responses: responses);
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(500, 1400);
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
          supportedLocales: AppLocalizations.supportedLocales,
          home: notificationSettingsPageForTesting(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Finder tileSubtitle(String title, String subtitle) => find.descendant(
    of: find.widgetWithText(ListTile, title),
    matching: find.text(subtitle),
  );

  SwitchListTile switchTile(WidgetTester tester, String title) =>
      tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, title));

  testWidgets('shows each kind of chat and switch as the rules say', (
    tester,
  ) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(group: 'mentionsOnly', calls: false),
    });

    expect(tileSubtitle('Direct chats', 'All messages'), findsOneWidget);
    expect(tileSubtitle('Group chats', 'Mentions only'), findsOneWidget);
    expect(switchTile(tester, '@room').value, isTrue);
    expect(switchTile(tester, 'Invitations').value, isTrue);
    expect(switchTile(tester, 'Calls').value, isFalse);
  });

  testWidgets('hides a switch the server has no rule for', (tester) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(roomMentions: null),
    });

    expect(find.widgetWithText(SwitchListTile, '@room'), findsNothing);
    expect(find.widgetWithText(SwitchListTile, 'Invitations'), findsOneWidget);
  });

  testWidgets('follows rules changed on another device', (tester) async {
    await pumpPage(tester, {'notification_defaults': _defaults()});

    native.emit('notification_defaults', _defaults(direct: 'mentionsOnly'));
    await tester.pumpAndSettle();

    expect(tileSubtitle('Direct chats', 'Mentions only'), findsOneWidget);
  });

  testWidgets('a mismatch shows and picking a mode for it writes both rules', (
    tester,
  ) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(group: 'mismatched'),
      'set_default_notification_mode': (Map<String, Object?> args) {
        native.emit('notification_defaults', _defaults());
        return null;
      },
    });
    expect(
      tileSubtitle(
        'Group chats',
        'Encrypted and unencrypted chats differ. Tap to fix',
      ),
      findsOneWidget,
    );

    await tester.tap(find.text('Group chats'));
    await tester.pumpAndSettle();
    final dialog = find.byType(AlertDialog);
    expect(
      find.descendant(
        of: dialog,
        matching: find.textContaining('set differently'),
      ),
      findsOneWidget,
    );
    await tester.tap(
      find.descendant(of: dialog, matching: find.text('All messages')),
    );
    await tester.pumpAndSettle();

    expect(native.argsOf('set_default_notification_mode'), [
      {'chats': 'group', 'mode': 'allMessages'},
    ]);
    expect(dialog, findsNothing);
    expect(tileSubtitle('Group chats', 'All messages'), findsOneWidget);
  });

  testWidgets('a mode the server refused keeps the picker open with why', (
    tester,
  ) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(),
      'set_default_notification_mode': _failure,
    });

    await tester.tap(find.text('Direct chats'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text('Mentions only'),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(
      find.textContaining('Could not change the notification rules'),
      findsOneWidget,
    );
    final selected = tester.widget<RadioGroup<DefaultNotificationMode>>(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(RadioGroup<DefaultNotificationMode>),
      ),
    );
    expect(selected.groupValue, DefaultNotificationMode.allMessages);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a switch writes its rule and shows what came back', (
    tester,
  ) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(),
      'set_notification_switch': (Map<String, Object?> args) {
        native.emit('notification_defaults', _defaults(invites: false));
        return null;
      },
    });

    await tester.tap(find.text('Invitations'));
    await tester.pumpAndSettle();

    expect(native.argsOf('set_notification_switch'), [
      {'switch': 'invites', 'enabled': false},
    ]);
    expect(switchTile(tester, 'Invitations').value, isFalse);
  });

  testWidgets('a switch the server refused stays and says why inline', (
    tester,
  ) async {
    await pumpPage(tester, {
      'notification_defaults': _defaults(),
      'set_notification_switch': _failure,
    });

    await tester.tap(find.text('Calls'));
    await tester.pumpAndSettle();

    expect(switchTile(tester, 'Calls').value, isTrue);
    expect(
      find.textContaining('Could not change the notification rules'),
      findsOneWidget,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('rules that could not be read say so inline', (tester) async {
    await pumpPage(tester, {'notification_defaults': _failure});

    expect(find.text('Could not load the notification rules'), findsOneWidget);
    expect(find.text('Direct chats'), findsNothing);
  });

  testWidgets('the device-only mentions switch stays', (tester) async {
    await pumpPage(tester, {'notification_defaults': _defaults()});

    expect(
      find.widgetWithText(SwitchListTile, 'Mentions only on this device'),
      findsOneWidget,
    );
  });
}
