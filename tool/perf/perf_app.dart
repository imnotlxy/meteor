// Shared by the integration tests in tool/perf: the seeded data from
// perf.json, the app data snapshot, the window size and finding rooms in the
// room list.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/room_list/room_list_page.dart';
import 'package:meteor/services/app_data_directory.dart';

const perfHomeserver = String.fromEnvironment('PERF_HOMESERVER');
const perfUser = String.fromEnvironment('PERF_USER');
const perfPassword = String.fromEnvironment('PERF_PASSWORD');
const perfSender = String.fromEnvironment('PERF_SENDER');
const perfSenderPassword = String.fromEnvironment('PERF_SENDER_PASSWORD');
const perfMixedRoomId = String.fromEnvironment('PERF_ROOM_MIXED');
const perfTextRoomId = String.fromEnvironment('PERF_ROOM_TEXT');

/// `login`, `save`, `restore` or empty; see [prepareDataDirectory].
const perfDataMode = String.fromEnvironment('PERF_DATA');

const mixedRoom = 'Perf room';
const textRoom = 'Perf text';
const mediaRoom = 'Perf media';

const windowWidth = 1280;
const windowHeight = 720;

Future<void> wait(int milliseconds) =>
    Future<void>.delayed(Duration(milliseconds: milliseconds));

/// The app has no way to read its data directory from outside on macOS (the
/// App Group container is off limits to ssh sessions), so the test itself
/// keeps the snapshot next to it.
///
/// - `login`: start from an empty directory and sign in with the password
///   (the app only offers OAuth against the test server).
/// - `save`: copy the directory to the snapshot before starting.
/// - `restore`: replace the directory with the snapshot before starting.
Future<void> prepareDataDirectory() async {
  final directory = Directory(await AppDataDirectory.resolve());
  final snapshot = Directory('${directory.path}-perf-snapshot');
  switch (perfDataMode) {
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
      throw ArgumentError.value(perfDataMode, 'PERF_DATA');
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
Future<void> resizeWindow(int width, int height) async {
  if (Platform.isMacOS) {
    await const MethodChannel(
      'cc.lxy.meteor/perf_window',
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
class RemoteSender {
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
      Uri.parse('$perfHomeserver$path'),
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
      'identifier': {'type': 'm.id.user', 'user': perfSender},
      'password': perfSenderPassword,
    });
    _token = response['access_token'] as String;
  }

  Future<void> sendText(String roomId, String body) => _call(
    'PUT',
    '/_matrix/client/v3/rooms/$roomId/send/m.room.message/perf${++_transaction}',
    {'msgtype': 'm.text', 'body': body},
  );
}

Finder roomTile(String name) =>
    find.descendant(of: find.byType(RoomListPage), matching: find.text(name));

Finder chatScrollable() => find.descendant(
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
Future<void> revealRoom(String name) async {
  if (roomTile(name).evaluate().isEmpty) {
    _roomListPosition().jumpTo(0);
    await SchedulerBinding.instance.endOfFrame;
  }
  for (var i = 0; i < 60 && roomTile(name).evaluate().isEmpty; i++) {
    final position = _roomListPosition();
    position.jumpTo((position.pixels + 200).clamp(0, position.maxScrollExtent));
    await SchedulerBinding.instance.endOfFrame;
  }
  if (roomTile(name).evaluate().isEmpty) {
    throw StateError('Room "$name" is not in the room list');
  }
  await Scrollable.ensureVisible(
    roomTile(name).evaluate().first,
    alignment: 0.5,
  );
  await wait(300);
}

Future<void> waitUntil(
  bool Function() condition, {
  required String what,
}) async {
  for (var i = 0; i < 1200; i++) {
    if (condition()) {
      return;
    }
    await wait(100);
  }
  throw StateError('Timed out waiting for $what');
}

Future<void> waitFor(Finder finder, {required String what}) =>
    waitUntil(() => finder.evaluate().isNotEmpty, what: what);

/// Waits until the room list shows `room`, "Perf room" unless named. The
/// rooms arrive with the first sync, and with the rooms from
/// `seed.py --mem-rooms` it is not among the first tiles, so it may only be
/// found after the list has filled up.
Future<void> waitForRoomList({String room = mixedRoom}) async {
  await waitFor(find.byType(RoomListPage), what: 'the room list');
  for (var attempt = 0; ; attempt++) {
    try {
      await revealRoom(room);
      return;
    } on StateError {
      if (attempt == 120) {
        rethrow;
      }
      await wait(1000);
    }
  }
}
