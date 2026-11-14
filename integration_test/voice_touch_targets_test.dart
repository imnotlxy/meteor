import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/fake_microphone.dart';
import 'support/meteor_app.dart';
import 'support/scenario.dart';

Finder _bubble(String text) => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.textContaining(text, findRichText: true),
);

Finder _tile(String lastMessage) => find.descendant(
  of: find.byType(RoomTile),
  matching: find.textContaining(lastMessage, findRichText: true),
);

Future<void> _send(MeteorApp app, String text) async {
  await app.enterText(find.byType(TextField).last, text);
  await app.tap(find.byTooltip('发送消息'));
}

/// Both widths in both themes, as the composer is laid out differently and
/// colored differently in each.
Future<void> _shootEverywhere(MeteorApp app, String name) async {
  for (final (mode, modeName) in const [
    (ThemeMode.light, 'light'),
    (ThemeMode.dark, 'dark'),
  ]) {
    await app.settings.setThemeMode(mode);
    for (final (size, sizeName) in const [
      (Size(1280, 720), 'wide'),
      (Size(400, 720), 'narrow'),
    ]) {
      await app.resize(size);
      await app.settle();
      await app.shot('$name-$sizeName-$modeName');
    }
  }
  await app.settings.setThemeMode(ThemeMode.light);
  await app.resize(const Size(1280, 720));
}

Future<void> _recordOneSecond(MeteorApp app) async {
  final finger = await app.press(find.byIcon(Icons.mic_none_rounded));
  await app.waitFor(find.text('0:01'));
  await app.release(finger);
  await app.waitFor(find.byTooltip('删除录音'));
}

/// A bubble of a room just opened can be there before it takes pointers.
Future<void> _openMenuOf(MeteorApp app, String message) async {
  await app.waitFor(_bubble(message).hitTestable());
  await app.settle();
  await app.secondaryTap(_bubble(message));
}

Future<void> _openMoreMenu(MeteorApp app, String message) async {
  await _openMenuOf(app, message);
  await app.tap(find.text('更多'));
}

Future<void> _selectMessage(MeteorApp app, String message) async {
  await _openMoreMenu(app, message);
  await app.tap(find.text('选择'));
  await app.waitFor(find.text('已选择 1 条'));
  await app.settle();
}

/// Tabs until a row of the timeline other than [selected]'s has the focus, or
/// gives up quietly: on a build without focusable rows the caller's next step
/// tells what became of it.
Future<void> _tabToARowOtherThan(MeteorApp app, String selected) async {
  final timeline = app.rectOf(find.byType(ChatRoomPage));
  final selectedCenter = app.rectOf(_bubble(selected)).center;
  bool isOnAnotherRow() {
    final node = primaryFocus;
    if (node?.context == null) return false;
    final focused = node!.rect;
    return focused.left >= timeline.left - 8 &&
        focused.top > timeline.top + kToolbarHeight &&
        focused.width > timeline.width / 2 &&
        !focused.contains(selectedCenter);
  }

  for (var tabs = 0; tabs < 40 && !isOnAnotherRow(); tabs++) {
    await app.pressKey(LogicalKeyboardKey.tab);
  }
}

void main() {
  scenario('the small controls of the composer keep their place and look', (
    scenario,
  ) async {
    await installFakeMicrophone();
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Field notes', invite: [me]);
    await me.join(room);
    await friend.sendText(room, 'Original words');

    final directChat = await friend.createRoom(
      'Side chat',
      invite: [me],
      isDirect: true,
    );
    await me.join(directChat);
    await me.setAccountData('m.direct', {
      friend.userId: [directChat],
    });
    await me.sendText(directChat, 'Words to rework');
    await friend.sendText(directChat, 'Tea at four?');

    var refusesSends = false;
    scenario.homeserver.refuseMessagesWhile(() => refusesSends);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'language': 'zh_Hans'},
    );
    await app.resize(const Size(1280, 720));
    await app.tap(find.text('Field notes'));

    await app.secondaryTap(_bubble('Original words'));
    await app.tap(find.text('回复'));
    await app.waitFor(find.byTooltip('取消回复'));
    await _shootEverywhere(app, 'reply-composer');

    await _send(app, 'A reply of mine');
    await friend.waitForText(room, 'A reply of mine');
    await friend.sendText(room, 'Got it');
    await app.waitFor(_bubble('Got it'));
    await _shootEverywhere(app, 'reply-in-bubble');

    await _recordOneSecond(app);
    await _shootEverywhere(app, 'pending-voice');
    await app.tap(find.byTooltip('删除录音'));
    await app.waitUntil(
      'the recording to go',
      () => !find.byTooltip('删除录音').tryEvaluate(),
    );

    refusesSends = true;
    await _send(app, 'Refused words');
    await app.waitFor(find.byIcon(Icons.error_rounded));
    await _shootEverywhere(app, 'failed-send');

    // The refusal wedged the first message, which pauses the room's queue
    // until the user acts, so this one keeps showing the clock. Offline it
    // would flicker between waiting and sending with every retry.
    await _send(app, 'Waiting words');
    await app.waitFor(find.byIcon(Icons.schedule_rounded));
    await _shootEverywhere(app, 'waiting-send');

    await _selectMessage(app, 'Got it');
    await _tabToARowOtherThan(app, 'Got it');
    await _shootEverywhere(app, 'selection-focus');
    await app.tap(find.byTooltip('退出选择'));
    await app.waitUntil(
      'the selection to end',
      () => !find.text('已选择 1 条').tryEvaluate(),
    );

    // A private reply is what leaves an edit pending: it shows the quote in
    // the direct chat, and the edit there waits behind the banner.
    await app.tap(_tile('Tea at four?'));
    await _openMenuOf(app, 'Words to rework');
    await app.tap(find.text('编辑'));
    await app.waitFor(find.byTooltip('取消编辑'));
    await app.tap(find.text('Field notes'));
    await _openMoreMenu(app, 'Got it');
    await app.tap(find.text('私聊回复'));
    final banner = find.textContaining('继续编辑', findRichText: true);
    await app.waitFor(banner);
    await _shootEverywhere(app, 'edit-banner');

    // Everything below presses beside what is drawn. It comes after all the
    // shots, so that a build without these touch areas still takes them.
    await app.settle();
    await app.touchAt(
      Offset(
        app.rectOf(banner).center.dx,
        app.rectOf(find.byIcon(Icons.edit_note_rounded)).bottom + 11,
      ),
    );
    final cancelEdit = find.byTooltip('取消编辑');
    await app.waitFor(cancelEdit);
    await app.settle();
    await app.touchAt(app.rectOf(cancelEdit).center + const Offset(-22, 16));
    await app.waitUntil(
      'the edit to be cancelled',
      () => !cancelEdit.tryEvaluate(),
    );

    await app.tap(find.text('Field notes'));
    await _recordOneSecond(app);
    final clearRecording = find.byTooltip('删除录音');
    await app.settle();
    await app.touchAt(app.rectOf(clearRecording).center + const Offset(0, 20));
    await app.waitUntil(
      'the recording to go',
      () => !clearRecording.tryEvaluate(),
    );

    await app.settle();
    await app.touchAt(
      app.rectOf(find.byIcon(Icons.error_rounded)).center +
          const Offset(-20, 0),
    );
    await app.waitFor(find.text('重试'));
    await app.pressKey(LogicalKeyboardKey.escape);
    await app.waitUntil(
      'the options to close',
      () => !find.text('重试').tryEvaluate(),
    );
    await app.settle();

    await _selectMessage(app, 'Got it');
    await _tabToARowOtherThan(app, 'Got it');
    await app.pressKey(LogicalKeyboardKey.space);
    await app.waitFor(find.text('已选择 2 条'));
  }, skip: noMicrophoneHere);
}
