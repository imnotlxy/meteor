// Timeline frame-timing scenarios for `flutter drive --profile`; see
// tool/perf/README.md. Each scenario is recorded with `traceAction` under its
// own report key, and tool/perf/perf_driver.dart turns the traces into
// timeline summaries.
//
// Needs the rooms from tool/perf/seed.py; their ids, the homeserver and the
// accounts come from the perf.json it writes (`--dart-define-from-file`).
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:meteor/main.dart' as app;
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/login_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _homeserver = String.fromEnvironment('PERF_HOMESERVER');
const _user = String.fromEnvironment('PERF_USER');
const _password = String.fromEnvironment('PERF_PASSWORD');
const _sender = String.fromEnvironment('PERF_SENDER');
const _senderPassword = String.fromEnvironment('PERF_SENDER_PASSWORD');
const _mixedRoomId = String.fromEnvironment('PERF_ROOM_MIXED');

/// `login`, `save`, `restore` or empty; see [_prepareDataDirectory].
const _dataMode = String.fromEnvironment('PERF_DATA');

/// Comma-separated scenario keys to trace, `none` to only start the app, or
/// empty for all of them.
const _scenarios = String.fromEnvironment('PERF_SCENARIOS');

const _mixedRoom = 'Perf room';
const _textRoom = 'Perf text';
const _mediaRoom = 'Perf media';

const _windowWidth = 1280;
const _windowHeight = 720;

bool _enabled(String key) =>
    _scenarios.isEmpty || _scenarios.split(',').contains(key);

Future<void> _wait(int milliseconds) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

/// The app has no way to read its data directory from outside on macOS (the
/// App Group container is off limits to ssh sessions), so the test itself
/// keeps the snapshot next to it.
///
/// - `login`: start from an empty directory and sign in with the password
///   (the app only offers OAuth against the test server).
/// - `save`: copy the directory to the snapshot before starting.
/// - `restore`: replace the directory with the snapshot before starting.
Future<void> _prepareDataDirectory() async {
  final directory = Directory(await AppDataDirectory.resolve());
  final snapshot = Directory('${directory.path}-perf-snapshot');
  switch (_dataMode) {
    case '':
      return;
    case 'login':
      await _deleteIfExists(directory);
    case 'save':
      await _deleteIfExists(snapshot);
      await _copyDirectory(directory, snapshot);
    case 'restore':
      if (!snapshot.existsSync()) {
        throw StateError('No snapshot at ${snapshot.path}; prepare first');
      }
      await _deleteIfExists(directory);
      await _copyDirectory(snapshot, directory);
    default:
      throw ArgumentError.value(_dataMode, 'PERF_DATA');
  }
}

Future<void> _deleteIfExists(Directory directory) async {
  if (directory.existsSync()) {
    await directory.delete(recursive: true);
  }
}

Future<void> _copyDirectory(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final entity in from.list(recursive: true, followLinks: false)) {
    final target = '${to.path}${entity.path.substring(from.path.length)}';
    if (entity is Directory) {
      await Directory(target).create(recursive: true);
    } else if (entity is File) {
      await File(target).parent.create(recursive: true);
      await entity.copy(target);
    }
  }
}

/// Resizes the real window, so the measured frames include the platform's
/// surface resize. On Linux this needs a sway session; on macOS the runner
/// built with METEOR_PERF (tool/perf/run.sh macos).
Future<void> _resizeWindow(int width, int height) async {
  if (Platform.isMacOS) {
    await const MethodChannel(
      'meteor/perf_window',
    ).invokeMethod<void>('setContentSize', {'width': width, 'height': height});
  } else if (Platform.isLinux && Platform.environment.containsKey('SWAYSOCK')) {
    final result = await Process.run('swaymsg', [
      '[pid=$pid] floating enable, resize set $width $height, '
          'move position 0 0',
    ]);
    if (result.exitCode != 0) {
      throw StateError('swaymsg failed: ${result.stdout}${result.stderr}');
    }
  } else {
    throw UnsupportedError('Resizing the window needs sway or macOS');
  }
}

/// Posts messages as a second account, like a chat partner would.
class _RemoteSender {
  final HttpClient _client = HttpClient();
  String? _token;
  int _transaction = DateTime.now().millisecondsSinceEpoch;

  Future<Map<String, dynamic>> _call(
    String method,
    String path,
    Object body,
  ) async {
    final request = await _client.openUrl(
      method,
      Uri.parse('$_homeserver$path'),
    );
    request.headers.contentType = ContentType.json;
    if (_token case final token?) {
      request.headers.set('Authorization', 'Bearer $token');
    }
    request.write(jsonEncode(body));
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    if (response.statusCode != HttpStatus.ok) {
      throw HttpException('$method $path: ${response.statusCode} $text');
    }
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<void> login() async {
    final response = await _call('POST', '/_matrix/client/v3/login', {
      'type': 'm.login.password',
      'identifier': {'type': 'm.id.user', 'user': _sender},
      'password': _senderPassword,
    });
    _token = response['access_token'] as String;
  }

  Future<void> sendText(String roomId, String body) => _call(
    'PUT',
    '/_matrix/client/v3/rooms/$roomId/send/m.room.message/perf${++_transaction}',
    {'msgtype': 'm.text', 'body': body},
  );
}

Finder _roomTile(String name) =>
    find.descendant(of: find.byType(RoomListPage), matching: find.text(name));

Finder _chatScrollable() => find.descendant(
  of: find.byType(ChatRoomPage),
  matching: find.byWidgetPredicate(
    (widget) =>
        widget is Scrollable && widget.axisDirection == AxisDirection.up,
  ),
);

ScrollPosition _roomListPosition() {
  final list = find.descendant(
    of: find.byType(RoomListPage),
    matching: find.byWidgetPredicate(
      (widget) =>
          widget is Scrollable && widget.axisDirection == AxisDirection.down,
    ),
  );
  return ((list.evaluate().first as StatefulElement).state as ScrollableState)
      .position;
}

/// The room list is lazily built, so a room further down only has a tile
/// once the list has been scrolled near it.
Future<void> _revealRoom(String name) async {
  if (_roomTile(name).evaluate().isEmpty) {
    _roomListPosition().jumpTo(0);
    await SchedulerBinding.instance.endOfFrame;
  }
  for (var i = 0; i < 40 && _roomTile(name).evaluate().isEmpty; i++) {
    final position = _roomListPosition();
    position.jumpTo((position.pixels + 200).clamp(0, position.maxScrollExtent));
    await SchedulerBinding.instance.endOfFrame;
  }
  if (_roomTile(name).evaluate().isEmpty) {
    throw StateError('Room "$name" is not in the room list');
  }
  await Scrollable.ensureVisible(
    _roomTile(name).evaluate().first,
    alignment: 0.5,
  );
  await _wait(300);
}

Future<void> _waitFor(Finder finder, {required String what}) async {
  for (var i = 0; i < 1200; i++) {
    if (finder.evaluate().isNotEmpty) {
      return;
    }
    await _wait(100);
  }
  throw StateError('Timed out waiting for $what');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('timeline perf', (tester) async {
    final metrics = <String, Object>{};
    await _prepareDataDirectory();
    unawaited(app.main());
    await _wait(500);
    await _resizeWindow(_windowWidth, _windowHeight);
    if (_dataMode == 'login') {
      await _waitFor(find.byType(LoginPage), what: 'the login page');
      await Hub.login(
        homeserverUrl: _homeserver,
        username: _user,
        password: _password,
      );
    }
    await _waitFor(_roomTile(_mixedRoom), what: 'the room list');
    // Lets the first sync after startup settle before anything is traced.
    await _wait(3000);

    Future<void> trace(String key, Future<void> Function() action) async {
      if (!_enabled(key)) {
        return;
      }
      await binding.traceAction(
        action,
        reportKey: key,
        streams: const ['Dart', 'Embedder', 'GC'],
      );
    }

    ScrollPosition position() =>
        tester.state<ScrollableState>(_chatScrollable()).position;

    Future<void> waitInteractive() async {
      while (true) {
        if (_chatScrollable().evaluate().isNotEmpty) {
          final current = position();
          if (current.hasContentDimensions && current.maxScrollExtent > 0) {
            return;
          }
        }
        await _wait(1);
      }
    }

    /// Returns the milliseconds from the tap until the timeline scrolls.
    Future<int> openRoom(String name) async {
      await _revealRoom(name);
      final watch = Stopwatch()..start();
      await tester.tap(_roomTile(name).first, warnIfMissed: false);
      await waitInteractive();
      return watch.elapsedMilliseconds;
    }

    if (_scenarios == 'none') {
      // Opening each room once leaves the event cache like a returning
      // user's, which is the state the snapshot should capture.
      if (_dataMode == 'login') {
        for (final name in [_mixedRoom, _textRoom, _mediaRoom]) {
          await openRoom(name);
          await _wait(2000);
        }
      }
      return;
    }

    final remote = _RemoteSender();
    await remote.login();

    /// Drags at a constant speed, one pointer move per frame.
    Future<void> uniformDrag(double pixelsPerSecond, int milliseconds) async {
      final gesture = await tester.startGesture(
        tester.getCenter(_chatScrollable()),
      );
      final watch = Stopwatch()..start();
      var last = 0;
      await gesture.moveBy(const Offset(0, 20));
      while (watch.elapsedMilliseconds < milliseconds) {
        await SchedulerBinding.instance.endOfFrame;
        final now = watch.elapsedMicroseconds;
        await gesture.moveBy(Offset(0, pixelsPerSecond * (now - last) / 1e6));
        last = now;
      }
      await gesture.up();
      await _wait(800);
    }

    Future<void> flings(int count, {required bool older}) async {
      for (var i = 0; i < count; i++) {
        await tester.fling(
          _chatScrollable(),
          Offset(0, older ? 500 : -500),
          4000,
          warnIfMissed: false,
        );
        await _wait(1100);
      }
    }

    List<String> newestEventIds(int count, {bool own = false}) {
      final messages = NativeTimeline(_mixedRoomId).readMessages() ?? const [];
      return [
        for (final message in messages.reversed)
          if (message.eventId case final eventId?
              when !message.isDeleted &&
                  !message.isSystem &&
                  (!own || message.isMe))
            eventId,
      ].take(count).toList();
    }

    await _revealRoom(_mixedRoom);

    await trace('open_room', () async {
      final watch = Stopwatch()..start();
      int? firstFrame;
      await tester.tap(_roomTile(_mixedRoom).first, warnIfMissed: false);
      void probe(Duration _) {
        if (find.byType(ChatRoomPage).evaluate().isNotEmpty) {
          firstFrame = watch.elapsedMilliseconds;
        } else {
          SchedulerBinding.instance.addPostFrameCallback(probe);
        }
      }

      SchedulerBinding.instance.addPostFrameCallback(probe);
      await waitInteractive();
      metrics['open_interactive_ms'] = watch.elapsedMilliseconds;
      metrics['open_first_frame_ms'] = firstFrame ?? -1;
      await _wait(2500);
    });
    if (!_enabled('open_room')) {
      await openRoom(_mixedRoom);
      await _wait(2500);
    }

    await trace('scroll_mixed', () => uniformDrag(1200, 8000));
    position().jumpTo(0);
    await _wait(1500);
    await trace('fling_mixed', () async {
      await flings(6, older: true);
      await flings(6, older: false);
    });

    position().jumpTo(0);
    await _wait(1500);
    final messagesBefore =
        NativeTimeline(_mixedRoomId).readMessages()?.length ?? 0;
    await trace('paginate', () async {
      final watch = Stopwatch()..start();
      while (watch.elapsedMilliseconds < 25000) {
        await tester.fling(
          _chatScrollable(),
          const Offset(0, 700),
          6000,
          warnIfMissed: false,
        );
        await _wait(700);
      }
    });
    metrics['paginate_messages_before'] = messagesBefore;
    metrics['paginate_messages_after'] =
        NativeTimeline(_mixedRoomId).readMessages()?.length ?? 0;

    // Not a traced scenario: the synchronous snapshot read is timed
    // directly, with a fresh decode cache (cold) and a filled one (warm).
    if (_enabled('snapshot')) {
      final cold = <int>[];
      final warm = <int>[];
      for (var i = 0; i < 10; i++) {
        final timeline = NativeTimeline(_mixedRoomId);
        var watch = Stopwatch()..start();
        metrics['snapshot_length'] = timeline.readMessages()?.length ?? 0;
        cold.add(watch.elapsedMicroseconds);
        for (var j = 0; j < 5; j++) {
          watch = Stopwatch()..start();
          timeline.readMessages();
          warm.add(watch.elapsedMicroseconds);
        }
        timeline.dispose();
      }
      metrics['snapshot_cold_us'] = cold;
      metrics['snapshot_warm_us'] = warm;
    }

    position().jumpTo(0);
    await _wait(2000);
    await trace('incoming_burst', () async {
      for (var i = 0; i < 60; i++) {
        unawaited(remote.sendText(_mixedRoomId, 'burst message $i'));
        await _wait(66);
      }
      await _wait(3000);
    });

    final reactionTargets = newestEventIds(5);
    await trace('reactions', () async {
      // The second pass removes the reactions the first one added.
      for (var pass = 0; pass < 2; pass++) {
        for (final eventId in reactionTargets) {
          unawaited(
            Hub.toggleReaction(
              roomId: _mixedRoomId,
              eventId: eventId,
              key: '🦄',
            ),
          );
          await _wait(400);
        }
      }
      await _wait(1500);
    });

    if (_enabled('delete')) {
      for (var i = 0; i < 6; i++) {
        await Hub.sendMessage(roomId: _mixedRoomId, body: 'to be deleted $i');
        await _wait(150);
      }
      await _wait(2500);
    }
    final deleteTargets = _enabled('delete')
        ? newestEventIds(6, own: true)
        : const <String>[];
    await trace('delete', () async {
      for (final eventId in deleteTargets) {
        unawaited(Hub.deleteMessage(_mixedRoomId, eventId));
        await _wait(700);
      }
      await _wait(2500);
    });

    await openRoom(_textRoom);
    await _wait(2000);
    await trace('scroll_text', () => uniformDrag(1200, 8000));
    await trace('fling_text', () async {
      await flings(5, older: true);
      await flings(5, older: false);
    });
    await openRoom(_mediaRoom);
    await _wait(2000);
    await trace('scroll_media', () => uniformDrag(1200, 8000));
    await trace('fling_media', () async {
      await flings(5, older: true);
      await flings(5, older: false);
    });

    await trace('switch_rooms', () async {
      final opens = <int>[];
      for (final name in [
        _mixedRoom,
        _textRoom,
        _mediaRoom,
        _mixedRoom,
        _textRoom,
        _mediaRoom,
        _mixedRoom,
      ]) {
        opens.add(await openRoom(name));
        await _wait(1200);
      }
      metrics['switch_interactive_ms'] = opens;
    });

    // Crosses the single/two-pane breakpoint in both directions.
    await trace('resize', () async {
      for (final width in [
        for (var w = _windowWidth; w >= 600; w -= 40) w,
        for (var w = 600; w <= _windowWidth; w += 40) w,
      ]) {
        await _resizeWindow(width, _windowHeight);
        await _wait(100);
      }
      await _wait(1000);
    });

    binding.reportData = {...?binding.reportData, 'metrics': metrics};
  });
}
