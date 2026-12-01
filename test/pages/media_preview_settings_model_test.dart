import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/pages/media_preview_settings_model.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

Map<String, Object?> _config(String mode, {bool hides = false}) => {
  'mediaPreviews': mode,
  'hidesInviteAvatars': hides,
};

void main() {
  late FakeNative native;
  late MediaPreviewPolicy policy;
  late MediaPreviewSettingsModel model;

  setUp(() {
    native = FakeNative(
      responses: {
        'media_preview_config': _config('on'),
        'set_media_preview_config': null,
      },
      failUnanswered: true,
    );
    MeteorNative.instanceForTesting = native;
    policy = MediaPreviewPolicy.forTesting()..start();
    model = MediaPreviewSettingsModel(policy);
  });
  tearDown(() {
    model.dispose();
    policy.dispose();
    MeteorNative.instanceForTesting = null;
  });

  test('asks for the settings when the account has none yet', () async {
    expect(model.config, isNull);
    expect(model.mode, isNull);
    await pumpEventQueue();

    expect(model.mode, MediaPreviewMode.on);
    expect(model.hidesInviteAvatars, isFalse);
  });

  test(
    'shows a choice at once and keeps it until sync brings it back',
    () async {
      await pumpEventQueue();

      model.chooseMode(MediaPreviewMode.off);
      expect(model.mode, MediaPreviewMode.off);
      expect(model.saving.contains(MediaPreviewSetting.previews), isTrue);
      expect(model.saving.contains(MediaPreviewSetting.invites), isFalse);
      await pumpEventQueue();
      expect(model.saving.isEmpty, isTrue);
      expect(model.mode, MediaPreviewMode.off);
      expect(
        native.argsOf('set_media_preview_config').single['mediaPreviews'],
        'off',
      );

      // Sync still has the old value for a moment, then the new one.
      native.emit('media_preview_config', _config('on'));
      await pumpEventQueue();
      expect(model.mode, MediaPreviewMode.off);
      native.emit('media_preview_config', _config('off'));
      await pumpEventQueue();
      expect(model.mode, MediaPreviewMode.off);
      native.emit('media_preview_config', _config('private'));
      await pumpEventQueue();
      expect(model.mode, MediaPreviewMode.private);
    },
  );

  test('takes no other choice of a setting while one is saved', () async {
    await pumpEventQueue();
    final saved = native.gates['set_media_preview_config'] = Completer<void>();

    model.chooseMode(MediaPreviewMode.off);
    model.chooseMode(MediaPreviewMode.private);
    model.chooseHidesInviteAvatars(true);
    await pumpEventQueue();

    expect(model.mode, MediaPreviewMode.off);
    expect(model.hidesInviteAvatars, isTrue);
    saved.complete();
    await pumpEventQueue();
    expect(native.argsOf('set_media_preview_config'), hasLength(2));
  });

  test('a choice that could not be saved goes back and says why, until '
      'the next choice', () async {
    await pumpEventQueue();
    native.responses['set_media_preview_config'] = commandFailure(
      'no',
      'network',
    );

    model.chooseHidesInviteAvatars(true);
    await pumpEventQueue();

    expect(model.hidesInviteAvatars, isFalse);
    expect(
      model.failureOf(MediaPreviewSetting.invites)?.code,
      HubErrorCode.network,
    );
    expect(model.failureOf(MediaPreviewSetting.previews), isNull);

    native.responses['set_media_preview_config'] = null;
    model.chooseHidesInviteAvatars(true);
    expect(model.failureOf(MediaPreviewSetting.invites), isNull);
    await pumpEventQueue();
  });

  test('a save the end of the session cut short says nothing', () async {
    await pumpEventQueue();
    native.responses['set_media_preview_config'] = commandFailure(
      'gone',
      'sessionEnded',
    );

    model.chooseMode(MediaPreviewMode.off);
    await pumpEventQueue();

    expect(model.mode, MediaPreviewMode.on);
    expect(model.failureOf(MediaPreviewSetting.previews), isNull);
  });

  test('once disposed it no longer follows the account', () async {
    await pumpEventQueue();
    var notifications = 0;
    model.addListener(() => notifications++);
    model.dispose();

    native.emit('media_preview_config', _config('off'));
    await pumpEventQueue();

    expect(notifications, 0);
    model = MediaPreviewSettingsModel(policy);
  });
}
