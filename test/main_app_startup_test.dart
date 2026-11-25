import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/main.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/root_page_switcher.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_native.dart';
import 'support/test_settings.dart';
import 'support/fake_notification_service.dart';

const _notPorted = NativeCommandResult(
  ok: false,
  error: 'Command configure_storage is not ported',
  json: null,
  bytes: null,
  errorCode: 'notPorted',
);

Widget _app() => MainApp(
  dataDir: '/unused',
  settings: createTestSettings(),
  initialFonts: const AppFonts(emoji: 'emoji', monospace: 'monospace'),
  notificationService: FakeNotificationService(),
);

void main() {
  tearDown(() => MeteorNative.instanceForTesting = null);

  final english = lookupAppLocalizations(const Locale('en'));
  final failure = hubErrorMessage(
    english,
    english.startupFailed,
    const HubException('', code: HubErrorCode.unknown),
  );

  testWidgets('a failed configure_storage ends startup with an error page', (
    tester,
  ) async {
    MeteorNative.instanceForTesting = FakeNative(
      responses: {'configure_storage': _notPorted},
      failUnanswered: true,
    );

    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();

    expect(find.text(failure), findsOneWidget);
  });

  testWidgets('a session that started wins over a late failure', (
    tester,
  ) async {
    final native = FakeNative(
      responses: {'configure_storage': _notPorted},
      failUnanswered: true,
    );
    final gate = native.gates['configure_storage'] = Completer<void>();
    MeteorNative.instanceForTesting = native;

    await tester.pumpWidget(_app());
    native.emit('session_restored', false);
    await tester.pumpAndSettle();
    gate.complete();
    await tester.pumpAndSettle();

    expect(find.text(failure), findsNothing);
  });

  testWidgets('the first page after the launch shows at once', (tester) async {
    final native = FakeNative(
      responses: {'configure_storage': _notPorted},
      failUnanswered: true,
    );
    native.gates['configure_storage'] = Completer<void>();
    MeteorNative.instanceForTesting = native;

    await tester.pumpWidget(_app());
    await tester.pumpAndSettle();
    native.emit('session_restored', false);
    await tester.pump();
    await tester.pump();

    expect(find.byType(LoginPage), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(RootPageSwitcher),
        matching: find.byType(RawImage),
      ),
      findsNothing,
    );
    final pageOpacity = tester.widget<FadeTransition>(
      find
          .descendant(
            of: find.byType(RootPageSwitcher),
            matching: find.byType(FadeTransition),
          )
          .first,
    );
    expect(pageOpacity.opacity.value, 1);
  });
}
