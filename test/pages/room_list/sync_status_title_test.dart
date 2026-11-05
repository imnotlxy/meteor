import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/room_list/sync_status_title.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/test_settings.dart';

const _rawError = 'error sending request: connection refused';

/// The indicator is shared by the whole app and keeps listening in the zone
/// of the test that first built it, so every status goes through one test.
void main() {
  late FakeNative native;

  setUpAll(() {
    native = FakeNative(responses: {'sync_state': _status('idle')});
    MeteorNative.instanceForTesting = native;
  });
  tearDownAll(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpTitle(
    WidgetTester tester, {
    required Locale locale,
    bool showMoreErrors = false,
  }) async {
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    if (showMoreErrors) {
      await tester.runAsync(() => settings.setShowMoreErrorMessages(true));
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: locale,
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: const Scaffold(body: SyncStatusTitle()),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> showStatus(
    WidgetTester tester,
    Map<String, Object?> status,
  ) async {
    native.emit('sync_state', _status('idle'));
    await tester.pump(const Duration(seconds: 3));
    native.emit('sync_state', status);
    await tester.pump(const Duration(seconds: 3));
    await tester.tap(find.byType(InkWell));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> closeDialog(WidgetTester tester) async {
    await tester.tap(find.byType(TextButton).first);
    await tester.pump(const Duration(milliseconds: 300));
    native.emit('sync_state', _status('idle'));
    await tester.pump(const Duration(seconds: 3));
  }

  testWidgets('a failing sync is explained in the language of the app', (
    tester,
  ) async {
    await pumpTitle(tester, locale: const Locale('zh'));

    await showStatus(
      tester,
      _status(
        'connecting',
        errorCode: 'unsupported',
        details: 'This homeserver does not support sliding sync',
        persistent: true,
      ),
    );
    expect(find.textContaining('此服务器不支持'), findsOneWidget);
    expect(find.textContaining('This homeserver'), findsNothing);
    await closeDialog(tester);

    await showStatus(
      tester,
      _status('connecting', errorCode: 'syncKeepsFailing', details: _rawError),
    );
    expect(find.text('可以连接到主服务器，但同步一直失败'), findsOneWidget);
    expect(find.text(_rawError), findsNothing);
    await closeDialog(tester);

    await pumpTitle(tester, locale: const Locale('en'), showMoreErrors: true);
    await showStatus(
      tester,
      _status('connecting', errorCode: 'network', details: _rawError),
    );
    expect(find.text('No network connection'), findsOneWidget);
    expect(find.text(_rawError), findsOneWidget);
    await closeDialog(tester);
  });
}

Map<String, Object?> _status(
  String state, {
  String? errorCode,
  String? details,
  bool persistent = false,
}) => {
  'state': state,
  'errorCode': errorCode,
  'errorDetails': details,
  'retryAtMillis': null,
  'persistent': persistent,
};
