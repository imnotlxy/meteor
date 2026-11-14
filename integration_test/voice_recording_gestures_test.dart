import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Icons, Offset, Size;

import 'support/fake_microphone.dart';
import 'support/scenario.dart';

void main() {
  scenario('a phone-sized window records by press, slide and lock', (
    scenario,
  ) async {
    await installFakeMicrophone();
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Field notes', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'themeMode': 'dark', 'language': 'zh_Hans'},
    );
    await app.resize(const Size(400, 720));
    await app.tap(find.text('Field notes'));

    final mic = find.byIcon(Icons.mic_none_rounded);
    Future<void> composerSettled() => app.waitUntil(
      'the composer to show only its text field',
      () => mic.evaluate().length == 1 && !find.text('左滑取消').tryEvaluate(),
    );

    final wandering = await app.press(mic);
    await app.waitFor(find.text('左滑取消'));
    await app.waitFor(find.text('0:01'));
    await app.slide(wandering, const Offset(-30, -20));
    await app.shot('holding');
    await app.release(wandering);
    await app.waitFor(find.byTooltip('删除录音'));
    await app.tap(find.byTooltip('删除录音'));
    await composerSettled();

    final cancelling = await app.press(mic);
    await app.waitFor(find.text('左滑取消'));
    await app.waitFor(find.text('0:01'));
    await app.slide(cancelling, const Offset(-90, 0));
    await app.waitFor(find.text('松手取消'));
    await app.waitFor(find.text('0:02'));
    await app.shot('release-to-cancel');
    await app.release(cancelling);
    await composerSettled();

    final locking = await app.press(mic);
    await app.waitFor(find.text('左滑取消'));
    await app.slide(locking, const Offset(0, -90));
    await app.waitFor(find.byTooltip('暂停录音'));
    await app.release(locking);
    await app.waitFor(find.text('0:01'));
    await app.shot('locked');

    await app.tap(find.byTooltip('暂停录音'));
    await app.waitFor(find.byTooltip('继续录音'));
    await app.waitUntil(
      'the recording panel to fade out',
      () => !find.textContaining(RegExp(r'^0:\d\d$')).tryEvaluate(),
    );
    await app.shot('paused');
  }, skip: noMicrophoneHere);
}
