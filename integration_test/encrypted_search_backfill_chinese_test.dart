import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/scenario.dart';
import 'support/search_backfill.dart';

void main() {
  scenario('fetching the history of an encrypted room in Chinese and dark', (
    scenario,
  ) async {
    final me = await scenario.homeserver.register('me');
    await roomWithHistory(scenario, me, '天文台');
    final history = holdHistory(scenario);

    final app = await scenario.launchApp(
      signedInAs: me,
      settings: {'themeMode': 'dark', 'language': 'zh_Hans'},
    );
    await openSearch(app, room: '天文台', tooltip: '搜索消息');
    await app.enterText(find.widgetWithText(TextField, '搜索消息'), '流星雨');
    await app.waitFor(onSearchPage(find.textContaining('正在补全')));
    await app.shot('backfilling-wide-dark-chinese');
    await app.resize(phoneSize);
    await app.settle();
    await app.shot('backfilling-narrow-dark-chinese');
    await app.resize(null);
    history.release();
    await app.waitFor(onSearchPage(find.text('只搜索本设备已解密的消息')));
  });
}
