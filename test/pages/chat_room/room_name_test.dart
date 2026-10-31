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

const _roomId = '!named:localhost';

class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  void emit(String name, Object? payload) =>
      _events.add(NativeEvent(name: name, payload: payload));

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
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({
          'roomId': args['roomId'],
          'users': <Object>[],
        }),
        _ => null,
      },
      bytes: null,
    );
  }
}

class _FakeTimeline implements ChatTimelineSource {
  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => const Stream.empty();

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => const [];

  @override
  void dispose() {}
}

Map<String, Object?> _summary(String id, String name) => {
  'id': id,
  'name': name,
  'isInvited': false,
  'isEncrypted': false,
  'isPinned': false,
  'isDirect': false,
  'isSpace': false,
  'activeMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'aliases': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
};

void main() {
  late _FakeNative native;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  testWidgets('the header follows a rename synced while the room is open', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Before',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                _FakeTimeline(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emit('room_summary', _summary('!other:localhost', 'Elsewhere'));
    await tester.pumpAndSettle();
    expect(find.text('Before'), findsOneWidget);

    native.emit('room_summary', _summary(_roomId, 'After'));
    await tester.pumpAndSettle();
    expect(find.text('After'), findsOneWidget);

    native.emit('room_list', [_summary(_roomId, 'Listed')]);
    await tester.pumpAndSettle();
    expect(find.text('Listed'), findsOneWidget);
  });
}
