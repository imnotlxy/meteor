import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/pages/media_preview_settings_page.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

const _serverError = NativeCommandResult(
  ok: false,
  error: 'Failed to save account data: 500',
  errorCode: 'server',
  json: null,
  bytes: null,
);

Map<String, Object?> _config(String previews, {bool hides = false}) => {
  'mediaPreviews': previews,
  'hidesInviteAvatars': hides,
};

void main() {
  late FakeNative native;
  late MediaPreviewPolicy policy;

  setUp(() {
    native = FakeNative(responses: {'media_preview_config': _config('on')});
    MeteorNative.instanceForTesting = native;
    policy = MediaPreviewPolicy.forTesting()..start();
  });

  tearDown(() {
    policy.dispose();
    MeteorNative.instanceForTesting = null;
  });

  Future<void> pump(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: MediaPreviewSettingsPage(policy: policy),
      ),
    );
    await tester.pumpAndSettle();
  }

  MediaPreviewMode? chosenMode(WidgetTester tester) => tester
      .widget<RadioGroup<MediaPreviewMode>>(
        find.byType(RadioGroup<MediaPreviewMode>),
      )
      .groupValue;

  bool hidesAvatars(WidgetTester tester) =>
      tester.widget<SwitchListTile>(find.byType(SwitchListTile)).value;

  testWidgets('shows the settings sync stored', (tester) async {
    await pump(tester);

    expect(chosenMode(tester), MediaPreviewMode.on);
    expect(hidesAvatars(tester), isFalse);
  });

  testWidgets('a choice is written and stays while sync brings it back', (
    tester,
  ) async {
    await pump(tester);
    final save = native.gates['set_media_preview_config'] = Completer<void>();

    await tester.tap(find.text('In private rooms'));
    await tester.pump();

    expect(native.argsOf('set_media_preview_config'), [
      {'mediaPreviews': 'private'},
    ]);
    expect(chosenMode(tester), MediaPreviewMode.private);

    save.complete();
    await tester.pumpAndSettle();
    expect(chosenMode(tester), MediaPreviewMode.private);

    native.emit('media_preview_config', _config('private'));
    await tester.pumpAndSettle();
    expect(chosenMode(tester), MediaPreviewMode.private);
  });

  testWidgets('hiding invite avatars writes only that', (tester) async {
    await pump(tester);

    await tester.tap(find.text('Hide avatars in invites'));
    await tester.pumpAndSettle();

    expect(native.argsOf('set_media_preview_config'), [
      {'hidesInviteAvatars': true},
    ]);
    expect(hidesAvatars(tester), isTrue);
  });

  testWidgets('a failed change goes back and says why under its group', (
    tester,
  ) async {
    native.responses['set_media_preview_config'] = _serverError;
    await pump(tester);

    await tester.tap(find.text('Never'));
    await tester.pumpAndSettle();

    expect(chosenMode(tester), MediaPreviewMode.on);
    expect(find.textContaining('Could not change media previews'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a change from another device shows', (tester) async {
    await pump(tester);

    native.emit('media_preview_config', _config('off', hides: true));
    await tester.pumpAndSettle();

    expect(chosenMode(tester), MediaPreviewMode.off);
    expect(hidesAvatars(tester), isTrue);
  });
}
