import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_tile.dart';
import 'package:meteor/widgets/menu_icon_button.dart';

import 'support/meteor_app.dart';
import 'support/scenario.dart';

const _phoneSize = Size(412, 915);

final _messageMenuRow = find.text('回复');
final _attachMenuRow = find.text('文件');
final _roomMenuRow = find.text('静音');
final _headerMenuRow = find.text('退出房间');

typedef _RowLook = ({
  double height,
  double labelStart,
  double? fontSize,
  FontWeight? fontWeight,
});

_RowLook _rowLook(MeteorApp app, Finder label) {
  final row = app.rectOf(
    find.ancestor(of: label, matching: find.byType(InkWell)).first,
  );
  final style =
      (label.evaluate().single.renderObject! as RenderParagraph).text.style;
  return (
    height: row.height,
    labelStart: app.rectOf(label).left - row.left,
    fontSize: style?.fontSize,
    fontWeight: style?.fontWeight,
  );
}

/// Leaves the menu of [label] open in both themes for the shots, and closes it
/// again. Not settle(): an open menu follows its anchor with a callback every
/// frame.
Future<_RowLook> _measureAndShoot(
  MeteorApp app,
  Finder label,
  String shotName,
) async {
  await app.waitFor(label.hitTestable());
  final fade = find.ancestor(of: label, matching: find.byType(FadeTransition));
  await app.waitUntil(
    'the menu to finish opening',
    () =>
        !fade.tryEvaluate() ||
        app.widget<FadeTransition>(fade.first).opacity.value == 1,
  );
  await app.useTheme(ThemeMode.light, Brightness.light);
  await app.shot('$shotName-light');
  await app.useTheme(ThemeMode.dark, Brightness.dark);
  await app.shot('$shotName-dark');
  final look = _rowLook(app, label);

  await app.pressKey(LogicalKeyboardKey.escape);
  await app.waitUntil('the menu to close', () => !label.tryEvaluate());
  return look;
}

void main() {
  scenario('every menu has the rows of the long press menu', (scenario) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('天文台', invite: [me]);
    await me.join(room);
    await friend.sendText(room, '今晚有流星雨');

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {
        'notificationsEnabled': false,
        'themeMode': 'light',
        'language': 'zh_Hans',
      },
    );
    await app.tap(find.text('天文台'));
    final message = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.textContaining('流星雨', findRichText: true),
    );
    final attachButton = find.byTooltip('添加附件');
    final headerMenuButton = find.descendant(
      of: find.byType(ChatRoomPage),
      matching: find.byType(MenuIconButton),
    );
    await app.waitFor(message.hitTestable());

    await app.secondaryTap(message);
    final messageRow = await _measureAndShoot(
      app,
      _messageMenuRow,
      'message-menu-wide',
    );
    await app.tap(attachButton);
    final attachRow = await _measureAndShoot(
      app,
      _attachMenuRow,
      'attach-menu-wide',
    );
    await app.secondaryTap(find.byType(RoomTile).first);
    final roomRow = await _measureAndShoot(app, _roomMenuRow, 'room-menu-wide');
    await app.tap(headerMenuButton);
    final headerRow = await _measureAndShoot(
      app,
      _headerMenuRow,
      'header-menu-wide',
    );

    await app.resize(_phoneSize);
    await app.waitFor(message.hitTestable());
    await app.secondaryTap(message);
    final narrowMessageRow = await _measureAndShoot(
      app,
      _messageMenuRow,
      'message-menu-narrow',
    );
    await app.tap(attachButton);
    final narrowAttachRow = await _measureAndShoot(
      app,
      _attachMenuRow,
      'attach-menu-narrow',
    );
    await app.tap(headerMenuButton);
    final narrowHeaderRow = await _measureAndShoot(
      app,
      _headerMenuRow,
      'header-menu-narrow',
    );

    // Last, so that a run against an older build still leaves all the shots.
    expect([
      attachRow,
      roomRow,
      headerRow,
      narrowMessageRow,
      narrowAttachRow,
      narrowHeaderRow,
    ], everyElement(messageRow));
  });
}
