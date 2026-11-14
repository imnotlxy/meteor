import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/shared_content.dart';
import 'package:meteor/pages/share_target_page.dart';
import 'package:meteor/services/accounts.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../support/fake_native.dart';

Map<String, Object?> _room(
  String name, {
  int? lastMessageAt,
  bool isInvited = false,
  bool isSpace = false,
  bool canSendMessages = true,
  bool isOutdatedVersion = false,
  String? successorId,
  List<String> aliases = const [],
  String? directUserId,
}) => {
  'id': '!${name.toLowerCase()}:localhost',
  'name': name,
  'isInvited': isInvited,
  'isEncrypted': false,
  'isEncryptionKnown': true,
  'isPinned': false,
  'isLowPriority': false,
  'isDirect': directUserId != null,
  'directUserId': ?directUserId,
  'isSpace': isSpace,
  'activeMembersCount': 3,
  'joinedMembersCount': 3,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
  'isMarkedUnread': false,
  'isOutdatedVersion': isOutdatedVersion,
  'showsMediaPreviews': true,
  'canSendMessages': canSendMessages,
  'aliases': aliases,
  'folders': <String>[],
  'heroNames': <String>[],
  'notificationMode': 'allMessages',
  if (successorId != null) 'successor': {'roomId': successorId},
  if (lastMessageAt != null)
    'lastMessage': {
      'preview': {'type': 'text', 'body': 'hi'},
      'timestampMillis': lastMessageAt,
      'senderId': '@bob:localhost',
      'senderName': 'Bob',
      'isOwnMessage': false,
      'isSystem': false,
      'isMention': false,
      'isReplacement': false,
    },
};

List<String> _names(Iterable<RoomSummary> rooms) => [
  for (final room in rooms) room.name,
];

Map<String, Object?> _account(String id, {bool isActive = false}) => {
  'id': id,
  'userId': '@$id:localhost',
  'homeserverUrl': 'https://localhost',
  'isActive': isActive,
  'needsSignIn': false,
  'unreadCount': 0,
  'unreadMentionsCount': 0,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('shareTargetRooms', () {
    final rooms = [
      for (final json in [
        _room('Older', lastMessageAt: 100),
        _room('Quiet'),
        _room('Newest', lastMessageAt: 300, aliases: ['#news:localhost']),
        _room('Another quiet'),
        _room('Middle', lastMessageAt: 200),
        _room('Invite', lastMessageAt: 400, isInvited: true),
        _room('Space', lastMessageAt: 400, isSpace: true),
        _room('Read only', lastMessageAt: 400, canSendMessages: false),
        _room('Upgraded', lastMessageAt: 400, successorId: '!new:localhost'),
        _room('Outdated', lastMessageAt: 400, isOutdatedVersion: true),
        _room('Bob', lastMessageAt: 50, directUserId: '@bob:localhost'),
      ])
        RoomSummary.fromJson(json),
    ];

    test('puts the most recently active chats first, quiet ones last', () {
      expect(_names(shareTargetRooms(rooms)), [
        'Newest',
        'Middle',
        'Older',
        'Bob',
        'Another quiet',
        'Quiet',
      ]);
    });

    test('leaves out chats a share cannot go to', () {
      expect(
        _names(shareTargetRooms(rooms)),
        isNot(
          anyOf([
            contains('Invite'),
            contains('Space'),
            contains('Read only'),
            contains('Upgraded'),
            contains('Outdated'),
          ]),
        ),
      );
    });

    test('finds chats by name, alias and direct chat partner', () {
      expect(_names(shareTargetRooms(rooms, query: ' QUIET ')), [
        'Another quiet',
        'Quiet',
      ]);
      expect(_names(shareTargetRooms(rooms, query: '#news')), ['Newest']);
      expect(_names(shareTargetRooms(rooms, query: '@bob')), ['Bob']);
      expect(shareTargetRooms(rooms, query: 'read only'), isEmpty);
    });
  });

  group('ShareTargetPage', () {
    const channel = MethodChannel('test/share_target');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    late FakeNative native;
    late List<String> finished;
    late IncomingShares shares;

    setUp(() {
      finished = [];
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'finish') finished.add(call.arguments as String);
        return null;
      });
      native = FakeNative(
        rooms: [
          _room('Older', lastMessageAt: 100),
          _room('Newest', lastMessageAt: 300),
          _room('Read only', lastMessageAt: 400, canSendMessages: false),
        ],
        responses: {
          'list_accounts': {
            'accounts': [_account('a', isActive: true), _account('b')],
          },
        },
      );
      MeteorNative.instanceForTesting = native;
      shares = IncomingShares(channel: channel)
        ..receive(const SharedContent(id: 'share', text: 'https://a.example'));
    });

    tearDown(() {
      messenger.setMockMethodCallHandler(channel, null);
      AccountsStore.instance.accountsForTesting = const [];
      MeteorNative.instanceForTesting = null;
    });

    Future<Future<RoomSummary?>> openPicker(
      WidgetTester tester, {
      double width = 400,
    }) async {
      tester.view.physicalSize = Size(width, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      late Future<RoomSummary?> picked;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  picked = showShareTargetPage(context, shares: shares),
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return picked;
    }

    testWidgets('lists the chats to share to and returns the one tapped', (
      tester,
    ) async {
      final picked = await openPicker(tester);

      expect(find.text('https://a.example'), findsOneWidget);
      expect(find.text('Read only'), findsNothing);
      expect(
        tester.getTopLeft(find.text('Newest')).dy,
        lessThan(tester.getTopLeft(find.text('Older')).dy),
      );
      expect(find.byType(ChoiceChip), findsNWidgets(2));

      await tester.tap(find.text('Older'));
      await tester.pumpAndSettle();

      expect((await picked)?.id, '!older:localhost');
      expect(shares.pending.value?.id, 'share');
      expect(finished, isEmpty);
    });

    testWidgets('search narrows the chats', (tester) async {
      await openPicker(tester, width: 1200);
      expect(find.byType(Dialog), findsOneWidget);

      await tester.enterText(find.byType(SearchBar), 'new');
      await tester.pumpAndSettle();

      expect(find.text('Newest'), findsOneWidget);
      expect(find.text('Older'), findsNothing);
    });

    testWidgets('a share with nothing to send offers no chats', (tester) async {
      shares.receive(const SharedContent(id: 'unreadable', unreadableCount: 2));
      await openPicker(tester);

      expect(find.text('Nothing of this can be sent'), findsOneWidget);
      expect(find.text('2 files could not be read'), findsOneWidget);
      expect(find.byType(SearchBar), findsNothing);
      expect(find.text('Newest'), findsNothing);
    });

    testWidgets('closing the page drops the share', (tester) async {
      final picked = await openPicker(tester);

      await tester.tap(find.byType(CloseButton));
      await tester.pumpAndSettle();

      expect(await picked, isNull);
      expect(shares.pending.value, isNull);
      expect(finished, ['share']);
    });

    testWidgets('going back drops the share', (tester) async {
      final picked = await openPicker(tester);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();

      expect(await picked, isNull);
      expect(shares.pending.value, isNull);
      expect(finished, ['share']);
    });
  });

  testWidgets('the sign-in notice tells of a waiting share', (tester) async {
    final shares = IncomingShares(channel: const MethodChannel('test/none'))
      ..receive(const SharedContent(id: 'share', text: 'hi'));
    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: appLocalizationsDelegates,
        supportedLocales: appSupportedLocales,
        home: Scaffold(body: PendingShareNotice(shares: shares)),
      ),
    );
    expect(find.byType(Card), findsOneWidget);

    await tester.tap(find.byType(TextButton));
    await tester.pumpAndSettle();

    expect(shares.pending.value, isNull);
    expect(find.byType(Card), findsNothing);
  });
}
