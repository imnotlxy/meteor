// G6: how the search index of an encrypted room fills from server history on a new device that only has the backup.
// seed: signs in, turns the backup on, sends G6_N messages to a new encrypted room and notes room and key.
// measure: signs in as a new device, recovers with the key and times the index reaching the start of the room.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meteor/main.dart' as app;
import 'package:meteor/models/room_security.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/native/hub.dart';

import '../perf_app.dart';

const _mode = String.fromEnvironment('G6_MODE');
const _count = 1000;

Map<String, int> _memory() {
  final status = File('/proc/self/status').readAsLinesSync();
  int kb(String key) => int.parse(
    status.firstWhere((l) => l.startsWith(key)).split(RegExp(r'\s+'))[1],
  );
  return {'rssKb': kb('VmRSS:'), 'hwmKb': kb('VmHWM:')};
}

Future<int> _backedUp() async {
  final client = HttpClient();
  var request = await client.postUrl(
    Uri.parse('$perfHomeserver/_matrix/client/v3/login'),
  );
  request.write(
    jsonEncode({
      'type': 'm.login.password',
      'identifier': {'type': 'm.id.user', 'user': perfUser},
      'password': perfPassword,
    }),
  );
  var body = await (await request.close()).transform(utf8.decoder).join();
  final token = (jsonDecode(body) as Map)['access_token'] as String;
  request = await client.getUrl(
    Uri.parse('$perfHomeserver/_matrix/client/v3/room_keys/version'),
  );
  request.headers.set('Authorization', 'Bearer $token');
  body = await (await request.close()).transform(utf8.decoder).join();
  return (jsonDecode(body) as Map)['count'] as int? ?? 0;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('g6 backfill', (tester) async {
    final file = File(Platform.environment['G6_FILE']!);
    final metrics = <String, Object>{};
    await prepareDataDirectory();
    unawaited(app.main());
    await wait(500);
    await resizeWindow(windowWidth, windowHeight);
    await waitFor(find.byType(LoginPage), what: 'the login page');
    await Hub.login(
      homeserverUrl: perfHomeserver,
      username: perfUser,
      password: perfPassword,
    );
    await waitFor(find.byType(RoomListPage), what: 'the room list');
    await wait(5000);
    if (_mode == 'seed') {
      final key = await Hub.enableBackup();
      final room = await Hub.createRoom(
        name: 'G6 backfill',
        inviteUserIds: const [],
        joinRule: RoomJoinRule.invite,
        publishInDirectory: false,
        isEncrypted: true,
      );
      for (var i = 0; i < _count; i++) {
        await Hub.sendMessage(
          roomId: room.roomId,
          body: 'backfill message $i with some words to index',
        );
      }
      while (await _backedUp() < _count ~/ 100) {
        await wait(1000);
      }
      await wait(20000);
      await file.writeAsString(
        jsonEncode({
          'room': room.roomId,
          'key': key,
          'keys': await _backedUp(),
        }),
      );
      metrics['seeded'] = _count;
    } else {
      final seeded = jsonDecode(await file.readAsString()) as Map;
      final roomId = seeded['room'] as String;
      final before = _memory();
      final clock = Stopwatch()..start();
      await Hub.recoverWithKey(seeded['key'] as String);
      metrics['recoverSeconds'] = clock.elapsedMilliseconds / 1000;
      unawaited(
        Hub.searchMessages(
          roomId: roomId,
          query: 'backfill',
          limit: 20,
          searchBackwardsLimit: 100000,
          useLocalIndex: true,
        ).then<void>((_) {}, onError: (Object _) {}),
      );
      var peakRss = 0;
      final missing = {for (var i = 0; i < _count; i += 37) i};
      final total = missing.length;
      double? completeSeconds;
      while (missing.isNotEmpty && clock.elapsed < const Duration(minutes: 8)) {
        final coverage = await Hub.searchIndexCoverage(roomId);
        if (coverage.historyComplete) {
          completeSeconds ??= clock.elapsedMilliseconds / 1000;
        }
        for (final i in missing.toList()) {
          final page = await Hub.searchMessages(
            roomId: roomId,
            query: 'message $i with',
            limit: 20,
            searchBackwardsLimit: 0,
            useLocalIndex: true,
          );
          if (page.messages.isNotEmpty) {
            missing.remove(i);
          }
        }
        peakRss = [
          peakRss,
          _memory()['rssKb']!,
        ].reduce((a, b) => a > b ? a : b);
        await wait(50);
      }
      final found = total - missing.length;
      final seconds = clock.elapsedMilliseconds / 1000;
      final coverage = await Hub.searchIndexCoverage(roomId);
      final all = await Hub.searchMessages(
        roomId: roomId,
        query: 'backfill',
        limit: 2000,
        searchBackwardsLimit: 0,
        useLocalIndex: true,
      );
      metrics['completeSeconds'] = completeSeconds ?? -1;
      metrics['allFound'] = all.messages.length;
      metrics['seconds'] = seconds;
      metrics['complete'] = coverage.historyComplete;
      metrics['oldestFound'] = found;
      metrics['before'] = before;
      metrics['after'] = _memory();
      metrics['peakRssKb'] = peakRss;
    }
    binding.reportData = {...?binding.reportData, 'metrics': metrics};
  }, timeout: Timeout.none);
}
