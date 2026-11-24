import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/sign_out.dart';

import '../support/fake_native.dart';
import '../support/test_settings.dart';

void main() {
  late SignOutController signOut;

  setUp(() {
    MeteorNative.instanceForTesting = FakeNative(
      responses: {
        'account_info': {'matrixId': '@me:example.org', 'displayName': 'Me'},
        'account_management': {'isExternal': false},
        'user_presences': <Object>[],
      },
    );
    signOut = SignOutController(
      removePusher: () async {},
      discardPushRegistration: () async {},
    )..start();
  });

  tearDown(() {
    signOut.dispose();
    AccountInfoStore.instance.clear();
    MeteorNative.instanceForTesting = null;
  });

  Future<AppSettingsController> pumpSettings(
    WidgetTester tester, {
    Locale locale = const Locale('en'),
  }) async {
    tester.view.physicalSize = const Size(600, 4000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.runAsync(settings.load);
    await tester.pumpWidget(
      SignOutScope(
        controller: signOut,
        child: AppSettingsScope(
          controller: settings,
          child: MaterialApp(
            locale: locale,
            localizationsDelegates: appLocalizationsDelegates,
            supportedLocales: appSupportedLocales,
            home: const SettingsPage(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return settings;
  }

  testWidgets('calls are an experimental feature, off until switched on', (
    tester,
  ) async {
    final settings = await pumpSettings(tester);
    final calls = find.widgetWithText(SwitchListTile, 'Voice and video calls');

    expect(find.text('Experimental features'), findsOneWidget);
    expect(find.textContaining('Experimental, may not work'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(calls).value, isFalse);

    await tester.tap(calls);
    await tester.pumpAndSettle();
    expect(settings.callsEnabled, isTrue);
    expect(tester.widget<SwitchListTile>(calls).value, isTrue);

    await tester.tap(calls);
    await tester.pumpAndSettle();
    expect(settings.callsEnabled, isFalse);
  });

  testWidgets('the same in Chinese', (tester) async {
    await pumpSettings(tester, locale: const Locale('zh', 'Hans'));

    expect(find.text('实验性功能'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, '语音和视频通话'), findsOneWidget);
  });
}
