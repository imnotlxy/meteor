import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';

final Uint8List _transparentPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00,
  0x0D, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00, 0x00, 0x00, 0x00, 0x49,
  0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

// `find.byTooltip` only knows the Flutter SDK's own `Tooltip`.
Finder _tooltip(String message) => find.byWidgetPredicate(
  (widget) =>
      widget is Tooltip &&
      (widget.message ?? widget.richMessage?.toPlainText()) == message,
);

ChatMessageReactionSender _sender(String userId, int at, {bool isMe = false}) =>
    ChatMessageReactionSender(
      userId: userId,
      timestamp: DateTime.fromMillisecondsSinceEpoch(at),
      isMe: isMe,
    );

RoomMember _member(
  String userId,
  String displayName, {
  bool isCurrentUser = false,
}) => RoomMember(
  userId: userId,
  displayName: displayName,
  membership: RoomMemberMembership.joined,
  role: RoomMemberRole.user,
  isCurrentUser: isCurrentUser,
);

/// Counts the elements read, to tell a pass over the first few apart from
/// one over everyone.
class _CountingList<E> extends ListBase<E> {
  final List<E> _elements;
  int visited = 0;

  _CountingList(this._elements);

  @override
  int get length => _elements.length;

  @override
  set length(int newLength) => throw UnsupportedError('fixed');

  @override
  E operator [](int index) {
    visited++;
    return _elements[index];
  }

  @override
  void operator []=(int index, E value) => throw UnsupportedError('fixed');
}

/// Knows no profiles beyond the members a test hands the chips.
class _NoProfilesNative extends MeteorNative {
  _NoProfilesNative() : super.forTesting();

  final List<List<String>> lookups = [];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
    String? accountId,
  ]) async {
    lookups.add((args['userIds']! as List).cast<String>());
    return NativeCommandResult(
      ok: true,
      error: null,
      json: jsonEncode({'profiles': <Object>[], 'failedUserIds': <String>[]}),
      bytes: null,
    );
  }
}

void main() {
  late List<(String, String?)> reacted;
  late MxcImageFetcher originalFetcher;
  late _NoProfilesNative native;

  setUp(() {
    reacted = [];
    originalFetcher = MxcImageCache.instance.fetcher;
    MeteorNative.instanceForTesting = native = _NoProfilesNative();
  });

  tearDown(() {
    MxcImageCache.instance.fetcher = originalFetcher;
    MeteorNative.instanceForTesting = null;
  });

  Widget buildChips(
    List<ChatMessageReaction> reactions, {
    List<RoomMember> members = const [],
    ValueChanged<String>? onOpenProfile,
  }) {
    return MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Center(
          child: messageReactionChipsForTesting(
            reactions: reactions,
            members: members,
            onOpenProfile: onOpenProfile,
            onReact: (key, {shortcode}) => reacted.add((key, shortcode)),
          ),
        ),
      ),
    );
  }

  testWidgets('shows an image reaction as its image with the count', (
    tester,
  ) async {
    MxcImageCache.instance.fetcher = (
      url,
      extent, {
      required original,
      required refetch,
    }) async => _transparentPng;

    await tester.pumpWidget(
      buildChips(const [
        ChatMessageReaction(
          key: 'mxc://localhost/chip-party',
          shortcode: ':party:',
          count: 2,
        ),
        ChatMessageReaction(key: '👍', count: 1),
      ]),
    );
    await tester.pump();

    final image = tester.widget<Image>(find.byType(Image));
    expect(image.semanticLabel, ':party:');
    expect(find.text('2'), findsOneWidget);
    expect(find.text('👍'), findsOneWidget);
    expect(find.text('mxc://localhost/chip-party'), findsNothing);
    expect(_tooltip(':party:'), findsOneWidget);
  });

  testWidgets('shows the shortcode while the image loads and if it fails', (
    tester,
  ) async {
    final pending = Completer<Uint8List?>();
    MxcImageCache.instance.fetcher = (
      url,
      extent, {
      required original,
      required refetch,
    }) => url.endsWith('loading') ? pending.future : Future.value(null);

    await tester.pumpWidget(
      buildChips(const [
        ChatMessageReaction(
          key: 'mxc://localhost/chip-loading',
          shortcode: ':cool:',
          count: 1,
        ),
        ChatMessageReaction(
          key: 'mxc://localhost/chip-broken',
          shortcode: 'fire',
          count: 3,
        ),
      ]),
    );
    await tester.pump();

    expect(find.text(':cool:'), findsOneWidget);
    expect(find.text(':fire:'), findsOneWidget);
    expect(find.text('3'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
    pending.complete(null);
  });

  testWidgets('shows a broken image without a shortcode to fall back on', (
    tester,
  ) async {
    MxcImageCache.instance.fetcher = (
      url,
      extent, {
      required original,
      required refetch,
    }) async => null;

    await tester.pumpWidget(
      buildChips(const [
        ChatMessageReaction(key: 'mxc://localhost/chip-anon', count: 1),
      ]),
    );
    await tester.pump();

    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    expect(_tooltip('Custom emoji'), findsOneWidget);
  });

  testWidgets('tapping an image chip toggles it with its shortcode', (
    tester,
  ) async {
    MxcImageCache.instance.fetcher = (
      url,
      extent, {
      required original,
      required refetch,
    }) async => null;

    await tester.pumpWidget(
      buildChips(const [
        ChatMessageReaction(
          key: 'mxc://localhost/chip-tap',
          shortcode: ':blob_wave:',
          count: 1,
          isMe: true,
        ),
        ChatMessageReaction(key: '😂', count: 1),
      ]),
    );
    await tester.pump();
    await tester.tap(find.text(':blob_wave:'));
    await tester.tap(find.text('😂'));

    expect(reacted, [
      ('mxc://localhost/chip-tap', ':blob_wave:'),
      ('😂', null),
    ]);
  });

  testWidgets('keeps an emoji reaction in my emoji from its senders sheet', (
    tester,
  ) async {
    final dataDir = Directory.systemTemp.createTempSync('meteor_chips_test');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);

    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: buildChips([
          ChatMessageReaction(
            key: '🇨🇳',
            count: 1,
            senders: [_sender('@a:x', 1)],
          ),
          ChatMessageReaction(
            key: 'not emoji',
            count: 1,
            senders: [_sender('@b:x', 2)],
          ),
        ]),
      ),
    );

    await tester.longPress(find.text('not emoji'));
    await tester.pumpAndSettle();
    expect(_tooltip('Add to my emoji'), findsNothing);
    await tester.tap(find.text('🇨🇳').last);
    await tester.pumpAndSettle();
    await tester.tap(_tooltip('Add to my emoji'));
    await tester.pumpAndSettle();
    expect(settings.customEmoji.value, const [CustomEmoji('🇨🇳')]);
    expect(reacted, isEmpty);
    expect(_tooltip('In my emoji'), findsOneWidget);
  });

  group('who reacted', () {
    setUp(
      () => MxcImageCache.instance.fetcher = (
        url,
        extent, {
        required original,
        required refetch,
      }) async => _transparentPng,
    );

    final members = [
      _member('@alice:x', 'Alice'),
      _member('@bob:x', 'Bob'),
      _member('@me:x', 'Me Myself', isCurrentUser: true),
    ];
    final thumbs = ChatMessageReaction(
      key: '👍',
      count: 3,
      isMe: true,
      senders: [
        _sender('@me:x', 2, isMe: true),
        _sender('@bob:x', 1),
        _sender('@stranger:x', 3),
      ],
    );
    final party = ChatMessageReaction(
      key: 'mxc://localhost/senders-party',
      shortcode: ':party:',
      count: 1,
      senders: [_sender('@alice:x', 4)],
    );

    List<String> listedNames(WidgetTester tester) => [
      for (final tile in tester.widgetList<ListTile>(
        find.descendant(
          of: find.byType(TabBarView),
          matching: find.byType(ListTile),
        ),
      ))
        ((tile.title! as EmojiText).data),
    ];

    testWidgets('a long press lists them with the own reaction first', (
      tester,
    ) async {
      final opened = <String>[];
      await tester.pumpWidget(
        buildChips(
          [thumbs, party],
          members: members,
          onOpenProfile: opened.add,
        ),
      );

      await tester.longPress(find.text('👍'));
      await tester.pumpAndSettle();

      expect(find.byType(BottomSheet), findsOneWidget);
      expect(find.text('Reactions'), findsOneWidget);
      expect(listedNames(tester), ['Me Myself', 'Bob', '@stranger:x']);
      expect(find.text('You'), findsOneWidget);
      expect(find.text('@bob:x'), findsOneWidget);
      expect(reacted, isEmpty);

      await tester.tap(find.text('Bob'));
      await tester.pumpAndSettle();
      expect(opened, ['@bob:x']);
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('has a tab for every reaction, image ones with their image', (
      tester,
    ) async {
      await tester.pumpWidget(buildChips([thumbs, party], members: members));
      await tester.pump();

      await tester.longPress(find.byType(Image));
      await tester.pumpAndSettle();
      expect(listedNames(tester), ['Alice']);
      final tabImages = tester.widgetList<Image>(
        find.descendant(of: find.byType(TabBar), matching: find.byType(Image)),
      );
      expect(tabImages.single.semanticLabel, ':party:');

      await tester.tap(
        find.descendant(of: find.byType(TabBar), matching: find.text('👍')),
      );
      await tester.pumpAndSettle();
      expect(listedNames(tester), ['Me Myself', 'Bob', '@stranger:x']);
    });

    testWidgets('a tap still toggles the reaction', (tester) async {
      await tester.pumpWidget(buildChips([thumbs], members: members));

      await tester.tap(find.text('👍'));
      await tester.pumpAndSettle();

      expect(reacted, [('👍', null)]);
      expect(find.byType(BottomSheet), findsNothing);
    });

    testWidgets('hovering names them, shortened for busy reactions', (
      tester,
    ) async {
      final crowd = ChatMessageReaction(
        key: '🎉',
        count: 13,
        senders: [for (var i = 0; i < 13; i++) _sender('@u$i:x', i)],
      );
      await tester.pumpWidget(buildChips([thumbs, crowd], members: members));

      expect(_tooltip('You, Bob, @stranger:x reacted with 👍'), findsOneWidget);
      final names = [for (var i = 0; i < 10; i++) '@u$i:x'].join(', ');
      expect(_tooltip('$names and 3 more reacted with 🎉'), findsOneWidget);

      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(gesture.removePointer);
      await gesture.addPointer(location: Offset.zero);
      await gesture.moveTo(tester.getCenter(find.text('👍')));
      await tester.pumpAndSettle();
      expect(
        find.text('You, Bob, @stranger:x reacted with 👍'),
        findsOneWidget,
      );
    });

    test('the hover summary only visits the senders it names', () {
      final senders = _CountingList([
        for (var i = 0; i < 5000; i++) _sender('@u$i:x', i),
      ]);
      final busy = ChatMessageReaction(
        key: '🎉',
        count: senders.length,
        senders: senders,
      );

      final summary = reactionSendersSummaryForTesting(
        lookupAppLocalizations(const Locale('en')),
        busy,
      );

      expect(summary, endsWith('@u9:x and 4990 more'));
      expect(senders.visited, lessThanOrEqualTo(10));
    });

    testWidgets('the chip tells screen readers the count and who reacted', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(buildChips([thumbs], members: members));

      expect(
        tester.getSemantics(find.byType(InkWell)),
        matchesSemantics(
          label: '👍, 3 reactions: You, Bob, @stranger:x',
          isButton: true,
          isFocusable: true,
          hasSelectedState: true,
          isSelected: true,
          hasTapAction: true,
          hasLongPressAction: true,
          hasFocusAction: true,
          hasDidGainAccessibilityFocusAction: true,
          onLongPressHint: 'Show who reacted',
        ),
      );
      semantics.dispose();
    });

    testWidgets('screen readers look up only the names the label shows', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      final crowd = ChatMessageReaction(
        key: '🎉',
        count: 1000,
        isMe: false,
        senders: [
          for (var index = 0; index < 1000; index++)
            _sender('@u$index:x', index),
        ],
      );
      await tester.pumpWidget(buildChips([crowd]));
      await tester.pumpAndSettle();
      expect(native.lookups, isEmpty);

      tester.semantics.performAction(
        find.semantics.byLabel(RegExp('^🎉')),
        SemanticsAction.didGainAccessibilityFocus,
      );
      await tester.pumpAndSettle();

      expect(native.lookups, [
        [for (var index = 0; index < 10; index++) '@u$index:x'],
      ]);
      semantics.dispose();
    });

    testWidgets('the context menu key opens a dialog on wide layouts', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(buildChips([thumbs], members: members));

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      expect(listedNames(tester), ['Me Myself', 'Bob', '@stranger:x']);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    });
  });

  group('quick reactions', () {
    Future<Object?> pickQuickReaction(
      WidgetTester tester, {
      required EmojiSkinTone skinTone,
      required String tap,
    }) async {
      Object? picked;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                picked = await Navigator.of(context).push<Object>(
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      body: Center(
                        child: quickReactionMenuRowForTesting(
                          skinTone: skinTone,
                        ),
                      ),
                    ),
                  ),
                );
              },
              child: const Text('open'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(tap));
      await tester.pumpAndSettle();
      return picked;
    }

    testWidgets('show and send the default skin tone where emoji take one', (
      tester,
    ) async {
      final picked = await pickQuickReaction(
        tester,
        skinTone: EmojiSkinTone.mediumDark,
        tap: '👍🏾',
      );

      expect(picked, const MessageMenuReaction('👍🏾'));
    });

    testWidgets('keep emoji without skin tones as they are', (tester) async {
      final picked = await pickQuickReaction(
        tester,
        skinTone: EmojiSkinTone.light,
        tap: '😂',
      );

      expect(picked, const MessageMenuReaction('😂'));
    });

    testWidgets('use the yellow emoji without a default skin tone', (
      tester,
    ) async {
      final picked = await pickQuickReaction(
        tester,
        skinTone: EmojiSkinTone.none,
        tap: '🙏',
      );

      expect(picked, const MessageMenuReaction('🙏'));
    });
  });
}
