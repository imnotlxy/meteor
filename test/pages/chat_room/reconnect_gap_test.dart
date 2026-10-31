import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!room:localhost';

/// Answers every hub command with an empty success, so the page can run
/// without the Rust library.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'pinned_messages' => jsonEncode({
          'roomId': _roomId,
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
        _ => null,
      },
      bytes: null,
    );
  }
}

/// Loaded before the reconnect; the newest messages follow from 1000 on.
const _shownBefore = 200;
const _missed = 100;

final _messages = <int, ChatMessage>{};

Finder _body(int index) => find.textContaining(RegExp('message $index(?!\\d)'));

/// Decoded once, as `NativeTimeline` keeps unchanged messages identical.
ChatMessage _message(int index) => _messages.putIfAbsent(
  index,
  () => ChatMessage(
    id: 'id$index',
    eventId: '\$event$index',
    senderId: '@bob:localhost',
    senderName: 'bob',
    body: 'message $index',
    timestamp: DateTime(2026, 10, 31, 12, index ~/ 60, index % 60),
  ),
);

/// After a reconnect, Rust shows the history loaded before it followed by
/// the newest messages, and fills the gap between them once it has loaded
/// the messages missed meanwhile.
class _FakeTimeline implements ChatTimelineSource {
  List<int> shown = [for (var i = 0; i < _shownBefore; i++) i];
  final StreamController<int> _changes = StreamController.broadcast();
  int _revision = 0;

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  List<ChatMessage>? readMessages() => [for (final i in shown) _message(i)];

  void show(List<int> shown) {
    this.shown = shown;
    _changes.add(++_revision);
  }

  @override
  void dispose() {}
}

void main() {
  late _FakeTimeline timeline;

  setUp(() {
    MeteorNative.instanceForTesting = _FakeNative();
    timeline = _FakeTimeline();
  });

  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpPage(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('filling the gap below the viewport keeps the read position', (
    tester,
  ) async {
    await pumpPage(tester);
    await tester.scrollUntilVisible(
      _body(80),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    final read = _body(
      List.generate(_shownBefore, (i) => i).firstWhere((i) {
        final body = _body(i);
        if (body.evaluate().isEmpty) return false;
        final top = tester.getTopLeft(body).dy;
        return top > 200 && top < 600;
      }),
    );
    final readAt = tester.getTopLeft(read).dy;

    const newest = [1000, 1001, 1002];
    timeline.show([for (var i = 0; i < _shownBefore; i++) i, ...newest]);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(read).dy, closeTo(readAt, 4));

    timeline.show([
      for (var i = 0; i < _shownBefore + _missed; i++) i,
      ...newest,
    ]);
    await tester.pumpAndSettle();

    expect(tester.getTopLeft(read).dy, closeTo(readAt, 4));
  });
}
