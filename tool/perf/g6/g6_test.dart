// G6 measurements that need the app's widget tree: send to echo, and signing three accounts in.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/main.dart' as app;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/hub.dart';

import '../perf_app.dart';

const _mode = String.fromEnvironment('G6_MODE');
const _sends = 40;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('g6', (tester) async {
    final metrics = <String, Object>{};
    await prepareDataDirectory();
    unawaited(app.main());
    await wait(500);
    await resizeWindow(windowWidth, windowHeight);
    if (_mode == 'accounts') {
      await waitFor(find.byType(LoginPage), what: 'the login page');
      for (final (index, name) in const ['tpl3', 'tpl2', 'tpl1'].indexed) {
        await Hub.login(
          homeserverUrl: perfHomeserver,
          username: name,
          password: '$name-pass',
        );
        await waitUntilAsync(
          () async => (await Hub.listAccounts()).length == index + 1,
        );
        await wait(4000);
      }
      await waitForRoomList();
      await wait(10000);
      metrics['accounts'] = (await Hub.listAccounts()).length;
    } else {
      await waitForRoomList();
      await wait(3000);
      await revealRoom(textRoom);
      await tester.tap(roomTile(textRoom).first);
      await waitFor(chatScrollable(), what: 'the timeline');
      await wait(3000);
      final spinner = find.descendant(
        of: find.byType(ChatRoomPage),
        matching: find.byType(CircularProgressIndicator),
      );
      final shown = <int>[];
      final acknowledged = <int>[];
      for (var i = 0; i < _sends; i++) {
        final body = 'g6 echo $i ${DateTime.now().microsecondsSinceEpoch}';
        final message = find.textContaining(body, findRichText: true);
        final clock = Stopwatch()..start();
        unawaited(Hub.sendMessage(roomId: perfTextRoomId, body: body));
        while (message.evaluate().isEmpty) {
          await wait(1);
        }
        shown.add(clock.elapsedMicroseconds);
        while (spinner.evaluate().isNotEmpty) {
          await wait(1);
        }
        acknowledged.add(clock.elapsedMicroseconds);
        await wait(300);
      }
      metrics['shownMicros'] = shown;
      metrics['acknowledgedMicros'] = acknowledged;
    }
    binding.reportData = {...?binding.reportData, 'metrics': metrics};
  }, timeout: Timeout.none);
}

Future<void> waitUntilAsync(Future<bool> Function() condition) async {
  while (!await condition()) {
    await wait(100);
  }
}
