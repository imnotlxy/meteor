import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/emoji_spans.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!reactions:localhost';

/// Answers what the chat room page asks for when it opens, and member
/// profile lookups once a test completes [profilesGate].
class _ProfilesNative extends MeteorNative {
  _ProfilesNative() : super.forTesting();

  final List<String> commands = [];
  final List<List<String>> profileLookups = [];
  Completer<void>? profilesGate;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    commands.add(name);
    if (name == 'room_member_profiles') {
      final userIds = (args['userIds']! as List).cast<String>();
      profileLookups.add(userIds);
      await profilesGate?.future;
      return NativeCommandResult(
        ok: true,
        error: null,
        json: jsonEncode({
          'profiles': [
            for (final userId in userIds)
              {
                'userId': userId,
                'displayName': 'Name of ${userId.substring(1, 4)}',
                'avatarUrl': null,
              },
          ],
          'failedUserIds': <String>[],
        }),
        bytes: null,
      );
    }
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'knock_requests' => jsonEncode({
          'roomId': args['roomId'],
          'requests': <Object>[],
        }),
        'own_membership' => jsonEncode({
          'roomId': args['roomId'],
          'membership': 'joined',
        }),
        'pinned_messages' => jsonEncode({
          'roomId': args['roomId'],
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'room_identity_warnings' => jsonEncode({
          'roomId': args['roomId'],
          'warnings': <Object>[],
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

ChatMessageReactionSender _sender(String userId, int at, {bool isMe = false}) =>
    ChatMessageReactionSender(
      userId: userId,
      timestamp: DateTime.fromMillisecondsSinceEpoch(at),
      isMe: isMe,
    );

ChatMessageReaction _reaction(
  String key,
  List<ChatMessageReactionSender> senders,
) => ChatMessageReaction(
  key: key,
  count: senders.length,
  isMe: senders.any((sender) => sender.isMe),
  senders: senders,
);

ChatMessage _message(
  List<ChatMessageReaction> reactions, {
  String body = 'Lunch?',
}) => ChatMessage(
  id: 'm1',
  eventId: r'$m1',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  timestamp: DateTime(2026, 1, 1, 10),
  reactions: reactions,
);

void main() {
  late Directory dataDir;
  late _ProfilesNative native;

  setUp(() async {
    native = _ProfilesNative();
    MeteorNative.instanceForTesting = native;
    dataDir = await Directory.systemTemp.createTemp('meteor_reactions_test');
  });
  tearDown(() async {
    clearChatRoomCaches();
    MeteorNative.instanceForTesting = null;
    await dataDir.delete(recursive: true);
  });

  Future<FakeTimeline> openRoom(
    WidgetTester tester,
    List<ChatMessage> messages,
  ) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: messages);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    return timeline;
  }

  List<String> listedNames(WidgetTester tester) => [
    for (final tile in tester.widgetList<ListTile>(
      find.descendant(
        of: find.byType(TabBarView),
        matching: find.byType(ListTile),
      ),
    ))
      (tile.title! as EmojiText).data,
  ];

  Finder tab(String key) =>
      find.descendant(of: find.byType(TabBar), matching: find.text(key));

  Future<void> openSenders(WidgetTester tester, String key) async {
    await tester.longPress(find.text(key).first);
    await tester.pumpAndSettle();
  }

  testWidgets('names who reacted from just their profiles, not the whole '
      'member list', (tester) async {
    await openRoom(tester, [
      _message([
        _reaction('👍', [
          _sender('@me:x', 1, isMe: true),
          _sender('@bob:x', 2),
          _sender('@ann:x', 3),
        ]),
      ]),
    ]);

    expect(native.profileLookups, isEmpty);
    expect(native.commands, isNot(contains('room_members')));
    await openSenders(tester, '👍');
    expect(native.profileLookups, [
      ['@me:x', '@bob:x', '@ann:x'],
    ]);
    expect(listedNames(tester), ['Name of me:', 'Name of bob', 'Name of ann']);
  });

  group('a reaction of a thousand people', () {
    final senders = [
      for (var index = 0; index < 1000; index++)
        _sender('@u$index:x', index, isMe: index == 0),
    ];
    final thousand = _message([_reaction('👍', senders)]);

    testWidgets('loading the message looks nobody up', (tester) async {
      await openRoom(tester, [thousand]);
      await tester.pumpAndSettle();

      expect(native.profileLookups, isEmpty);
    });

    testWidgets('hovering looks up the named people once', (tester) async {
      await openRoom(tester, [thousand]);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.text('👍').first));
      await tester.pumpAndSettle();

      expect(native.profileLookups, [
        [for (var index = 1; index < 10; index++) '@u$index:x'],
      ]);

      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(find.text('👍').first));
      await tester.pumpAndSettle();

      expect(native.profileLookups, hasLength(1));
    });

    testWidgets('the list looks up only the rows it shows', (tester) async {
      await openRoom(tester, [thousand]);
      await openSenders(tester, '👍');

      expect(native.profileLookups, hasLength(1));
      final shown = native.profileLookups.single;
      expect(shown.length, lessThan(30));
      expect(shown, [
        for (var index = 0; index < shown.length; index++) '@u$index:x',
      ]);

      await tester.drag(find.byType(ListView).last, const Offset(0, -300));
      await tester.pumpAndSettle();

      final scrolledTo = native.profileLookups.skip(1).expand((ids) => ids);
      expect(scrolledTo, isNotEmpty);
      expect(scrolledTo.length, lessThan(30));
      expect(scrolledTo.toSet().intersection(shown.toSet()), isEmpty);
      expect(listedNames(tester), everyElement(startsWith('Name of ')));
    });
  });

  testWidgets('the open list names people once their profiles arrive', (
    tester,
  ) async {
    final profilesGate = native.profilesGate = Completer();
    await openRoom(tester, [
      _message([
        _reaction('👍', [_sender('@bob:x', 2)]),
      ]),
    ]);
    await openSenders(tester, '👍');
    expect(listedNames(tester), ['@bob:x']);

    profilesGate.complete();
    await tester.pumpAndSettle();

    expect(listedNames(tester), ['Name of bob']);
  });

  testWidgets('the open list follows reactions added and removed, staying '
      'on the shown one', (tester) async {
    final timeline = await openRoom(tester, [
      _message([
        _reaction('👍', [_sender('@bob:x', 1)]),
        _reaction('🎉', [_sender('@ann:x', 2)]),
      ]),
    ]);
    await openSenders(tester, '🎉');
    expect(listedNames(tester), ['Name of ann']);

    timeline.replaceMessages([
      _message([
        _reaction('❤️', [_sender('@cat:x', 3)]),
        _reaction('👍', [_sender('@bob:x', 1)]),
        _reaction('🎉', [_sender('@ann:x', 2), _sender('@dan:x', 4)]),
      ]),
    ]);
    await tester.pumpAndSettle();

    expect(tab('❤️'), findsOneWidget);
    expect(listedNames(tester), ['Name of ann', 'Name of dan']);
    expect(
      find.descendant(of: find.byType(TabBar), matching: find.text('2')),
      findsOneWidget,
    );

    timeline.replaceMessages([
      _message([
        _reaction('❤️', [_sender('@cat:x', 3)]),
        _reaction('👍', [_sender('@bob:x', 1)]),
      ]),
    ]);
    await tester.pumpAndSettle();

    expect(tab('🎉'), findsNothing);
    expect(find.byType(BottomSheet), findsOneWidget);
    expect(listedNames(tester), ['Name of bob']);
  });

  testWidgets('the open list closes once the message has no reactions', (
    tester,
  ) async {
    final timeline = await openRoom(tester, [
      _message([
        _reaction('👍', [_sender('@bob:x', 1)]),
      ]),
    ]);
    await openSenders(tester, '👍');
    expect(find.byType(BottomSheet), findsOneWidget);

    timeline.replaceMessages([_message(const [])]);
    await tester.pumpAndSettle();

    expect(find.byType(BottomSheet), findsNothing);
  });
}
