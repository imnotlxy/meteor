// G6: opening a room after a cold process start (first message, screen full) and scrolling back to a fixed count.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meteor/main.dart' as app;
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';

import '../perf_app.dart';

const _mode = String.fromEnvironment('G6_MODE');
const _roomId = String.fromEnvironment(
  'G6_ROOM_ID',
  defaultValue: String.fromEnvironment('PERF_ROOM_TEXT'),
);
const _roomName = String.fromEnvironment(
  'G6_ROOM_NAME',
  defaultValue: textRoom,
);
const _screen = 20;
const _jump = bool.fromEnvironment('G6_JUMP');
const _direct = bool.fromEnvironment('G6_DIRECT');
const _page = int.fromEnvironment('G6_PAGE', defaultValue: 40);
const _target = int.fromEnvironment('G6_TARGET', defaultValue: 600);

int _rendered() => find
    .byWidgetPredicate((w) => w.runtimeType.toString() == '_MessageBubble')
    .evaluate()
    .length;

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('g6 open', (tester) async {
    final metrics = <String, Object>{};
    final sinceStart = Stopwatch()..start();
    await prepareDataDirectory();
    unawaited(app.main());
    await wait(500);
    await resizeWindow(windowWidth, windowHeight);
    if (perfDataMode == 'login') {
      await waitFor(find.byType(LoginPage), what: 'the login page');
      await Hub.login(
        homeserverUrl: perfHomeserver,
        username: perfUser,
        password: perfPassword,
      );
    }
    // Opened as soon as it is listed, so that what runs in the background
    // after signing in, such as fetching history for search, is still under
    // way as it would be for someone who opens a room right away.
    await waitForRoomList(room: _roomName);
    final timeline = NativeTimeline(_roomId);
    int count() => timeline.readMessages()?.length ?? 0;
    final series = <List<int>>[];
    const tapMark = String.fromEnvironment('G6_TAP_MARK');
    if (tapMark.isNotEmpty) {
      File(tapMark).writeAsStringSync(
        jsonEncode({'at': DateTime.now().microsecondsSinceEpoch / 1e6}),
      );
    }
    metrics['tapAfterStartMs'] = sinceStart.elapsedMilliseconds;
    final clock = Stopwatch()..start();
    await tester.tap(roomTile(_roomName).first, warnIfMissed: false);
    var last = (-1, -1);
    int? firstMessage, firstBubble, screenFull, bubblesAtFull;
    while (clock.elapsedMilliseconds < 20000) {
      final now = (count(), _rendered());
      if (now != last) {
        last = now;
        series.add([clock.elapsedMilliseconds, now.$1, now.$2]);
      }
      if (now.$1 > 0) firstMessage ??= clock.elapsedMilliseconds;
      if (now.$2 > 0) firstBubble ??= clock.elapsedMilliseconds;
      if (now.$1 >= _screen) {
        screenFull ??= clock.elapsedMilliseconds;
        bubblesAtFull ??= now.$2;
        if (_mode == 'scroll' ||
            clock.elapsedMilliseconds > screenFull + 1500) {
          break;
        }
      }
      await wait(2);
    }
    metrics['firstMessageMs'] = firstMessage ?? -1;
    metrics['firstBubbleMs'] = firstBubble ?? -1;
    metrics['screenFullMs'] = screenFull ?? -1;
    metrics['series'] = series;
    if (_mode == 'scroll') {
      await wait(1000);
      final before = count();
      final scroll = Stopwatch()..start();
      File(const String.fromEnvironment('G6_MARK')).writeAsStringSync(
        jsonEncode({'at': DateTime.now().microsecondsSinceEpoch / 1e6}),
      );
      final calls = <List<int>>[];
      if (_direct) {
        for (var i = 0; i < 40; i++) {
          final call = Stopwatch()..start();
          final atStart = await timeline.loadPrevious(_page);
          calls.add([call.elapsedMilliseconds, count()]);
          if (atStart) break;
        }
      }
      metrics['calls'] = calls;
      final position = tester.state<ScrollableState>(chatScrollable()).position;
      final steps = <List<int>>[];
      var seen = count();
      while (count() < _target && scroll.elapsedMilliseconds < 60000) {
        if (_jump) {
          position.jumpTo(position.maxScrollExtent);
          await wait(4);
          final now = count();
          if (now != seen) {
            seen = now;
            steps.add([scroll.elapsedMilliseconds, now]);
          }
        } else {
          await tester.fling(
            chatScrollable(),
            const Offset(0, 700),
            6000,
            warnIfMissed: false,
          );
          await wait(100);
        }
      }
      metrics['steps'] = steps;
      metrics['scrollMs'] = scroll.elapsedMilliseconds;
      metrics['scrollFrom'] = before;
      metrics['scrollTo'] = count();
    }
    binding.reportData = {...?binding.reportData, 'metrics': metrics};
  }, timeout: Timeout.none);
}
