import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/hub.dart';

import 'support/scenario.dart';

const _phoneSize = Size(400, 800);

Finder _onSearchPage(Finder finder) =>
    find.descendant(of: find.byType(RoomMessageSearchPage), matching: finder);

void main() {
  scenario('the search of an encrypted room in Chinese and dark', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('天文台', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'themeMode': 'dark', 'language': 'zh_Hans'},
    );
    await app.tap(find.text('天文台'));
    await friend.sendText(room, '東京タワーの近くで会いましょう');
    await friend.sendText(room, '서울에서 만나요');
    await friend.sendText(room, '今天晚上的流星雨很好看');
    await app.waitFor(find.textContaining('流星雨', findRichText: true));
    await friend.enableEncryption(room);
    await app.waitUntil(
      'the app to learn that the room is encrypted',
      () async => (await Hub.roomDetails(room)).isEncrypted,
    );
    await app.tap(find.byTooltip('搜索消息'));
    await app.waitFor(_onSearchPage(find.text('发送者')));
    await app.waitUntil(
      'the page to know that the index answers',
      () => !_onSearchPage(find.textContaining('搜索范围')).tryEvaluate(),
    );
    final searchField = find.widgetWithText(TextField, '搜索消息');

    await app.enterText(searchField, '流星');
    await app.waitFor(
      _onSearchPage(find.textContaining('流星雨', findRichText: true)),
    );
    await app.waitFor(_onSearchPage(find.text('只搜索本设备已解密的消息')));
    await app.shot('results-wide-dark-chinese');

    await app.enterText(searchField, '서울');
    await app.waitFor(
      _onSearchPage(find.textContaining('서울에서', findRichText: true)),
    );
    await app.resize(_phoneSize);
    await app.settle();
    await app.shot('results-narrow-dark-chinese');
    await app.resize(null);

    await app.tap(
      _onSearchPage(find.textContaining('서울에서', findRichText: true)),
    );
    await app.waitUntil(
      'the search page to close',
      () => !find.byType(RoomMessageSearchPage).tryEvaluate(),
    );
    await app.settle();
    await app.shot('jumped-to-result-dark-chinese');
  });
}
