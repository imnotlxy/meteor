import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/link_previews.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/media_previews.dart';
import '../../support/test_settings.dart';
import '../../support/message_documents.dart';
import '../../support/app_harness.dart';
import '../../support/builders.dart';

const _roomId = '!links:localhost';
const _page = 'https://example.org/rocket';
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

class _Browser extends UrlLauncherPlatform {
  final opened = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> canLaunch(String url) async => true;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(url);
    return true;
  }
}

ChatMessage _message(
  String id, {
  required String body,
  String? formattedBody,
  List<LinkPreview>? linkPreviews,
  MessageContent content = TextContent.text,
}) => chatMessage(
  id: id,
  eventId: '\$$id',
  senderId: '@erin:localhost',
  senderName: 'Erin',
  body: body,
  formattedBody: formattedBody,
  content: content,
  linkPreviews: linkPreviews,
  timestamp: DateTime(2026, 11, 14, 10),
);

const _rocket = LinkPreview(
  url: _page,
  title: 'Rocket launch',
  description: 'A rocket goes up.',
  siteName: 'Space News',
);

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);

/// The room as the room list has it.
Map<String, Object?> _summary({
  required bool isEncrypted,
  bool isEncryptionKnown = true,
}) => roomJson(
  id: _roomId,
  isEncrypted: isEncrypted,
  isEncryptionKnown: isEncryptionKnown,
  members: 2,
);

final _failure = commandFailure('offline');

void main() {
  readHtmlWithoutDocuments();
  showMediaPreviews();
  late List<String> asked;
  late List<({String roomId, bool inEncryptedRooms})> askedIn;
  late Map<String, Completer<LinkPreviewAnswer>> answers;
  late _Browser browser;
  late FakeNative native;
  late FakeTimeline timeline;
  late DateTime now;
  final defaultBrowser = UrlLauncherPlatform.instance;

  setUp(() {
    asked = [];
    askedIn = [];
    answers = {};
    now = DateTime(2026, 11, 14, 10);
    // Such as where the room was scrolled to by the test before.
    clearChatRoomCaches();
    LinkPreviews.instance
      ..clear()
      ..clock = (() => now)
      ..fetcher = (roomId, url, {required inEncryptedRooms}) {
        asked.add(url);
        askedIn.add((roomId: roomId, inEncryptedRooms: inEncryptedRooms));
        return (answers[url] ??= Completer()).future;
      };
    browser = _Browser();
    UrlLauncherPlatform.instance = browser;
    // Saving a setting runs the composer's recorder setup for real.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });

  tearDown(() {
    LinkPreviews.instance
      ..clear()
      ..clock = DateTime.now
      ..fetcher = Hub.linkPreview;
    UrlLauncherPlatform.instance = defaultBrowser;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
  });

  /// The room's encryption is read, then the message is found on screen
  /// after a frame, and only then asks.
  Future<void> settle(WidgetTester tester) async {
    for (var frame = 0; frame < 4; frame++) {
      await tester.pump(const Duration(milliseconds: 250));
    }
  }

  Widget chatRoom(AppSettingsController settings, {int? joinedMembersCount}) =>
      testApp(
        settings: settings,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          joinedMembersCount: joinedMembersCount,
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              timeline,
        ),
      );

  /// Opens the room with [messages]. Without [listed], the room list does
  /// not have the room, and the room's encryption is asked of Rust, which
  /// answers [isEncrypted], or with [encryption] where given.
  /// [asListed] opens it the way the room list does, with what [listed]
  /// says of it, so that sync telling the same again changes nothing.
  Future<AppSettingsController> openRoom(
    WidgetTester tester,
    List<ChatMessage> messages, {
    bool isEncrypted = false,
    bool previewsInUnencryptedRooms = true,
    Map<String, Object?>? listed,
    bool asListed = false,
    FakeAnswer? encryption,
  }) async {
    native = FakeNative(
      responses: {
        ...chatRoomResponses,
        'room_encryption': encryption ?? (args) => isEncrypted,
        'message_image': null,
      },
      rooms: [?listed],
    );
    MeteorNative.instanceForTesting = native;
    timeline = FakeTimeline(messages: messages);
    useViewSize(tester, const Size(1000, 900));
    final settings = testSettings();
    if (!previewsInUnencryptedRooms) {
      await tester.runAsync(
        () => settings.setLinkPreviewsIn(false, encrypted: false),
      );
    }
    await tester.pumpWidget(
      chatRoom(
        settings,
        joinedMembersCount: asListed
            ? listed!['joinedMembersCount']! as int
            : null,
      ),
    );
    await settle(tester);
    return settings;
  }

  Future<void> answer(
    WidgetTester tester,
    String url,
    LinkPreview? preview, {
    Duration holds = const Duration(hours: 24),
  }) async {
    answers[url]!.complete(
      LinkPreviewAnswer(preview: preview, freshUntil: now.add(holds)),
    );
    await tester.pump();
    await tester.pump();
  }

  /// The pictures the room's messages asked Rust for.
  List<Object?> imagesAsked() => [
    for (final args in native.argsOf('message_image')) args['imageSource'],
  ];

  testWidgets('a message in an unencrypted room shows the preview of the page '
      'it links to', (tester) async {
    await openRoom(tester, [_message('a', body: 'Look: $_page')]);

    expect(asked, [_page]);
    expect(find.byType(LinkPreviewCard), findsNothing);

    await answer(tester, _page, _rocket);

    expect(find.byType(LinkPreviewCard), findsOneWidget);
    expect(find.text('Rocket launch'), findsOneWidget);
    expect(find.text('A rocket goes up.'), findsOneWidget);
    expect(find.text('example.org'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the card names the page by its domain, not as a link', (
    tester,
  ) async {
    const page = 'https://www.example.org/rocket';
    await openRoom(tester, [_message('a', body: page)]);

    await answer(
      tester,
      page,
      const LinkPreview(url: page, title: 'Rocket launch', siteName: 'Space'),
    );

    final domain = tester.widget<Text>(
      find.descendant(
        of: find.byType(LinkPreviewCard),
        matching: find.text('example.org'),
      ),
    );
    final colorScheme = Theme.of(tester.element(find.byType(LinkPreviewCard)))
        .colorScheme;
    expect(domain.style?.color, colorScheme.onSurfaceVariant);
    expect(domain.style?.decoration, isNot(TextDecoration.underline));
    expect(find.text('Space'), findsNothing);
  });

  group('the card\'s look', () {
    const picture = '{"url":"mxc://localhost/picture"}';

    LinkPreview withPicture({int? width, int? height}) => LinkPreview(
      url: _page,
      title: 'Rocket launch',
      description: 'A rocket goes up. ' * 40,
      siteName: 'Space News',
      imageSource: picture,
      imageWidth: width,
      imageHeight: height,
    );

    Future<void> show(
      WidgetTester tester,
      LinkPreview preview, {
      String body = _page,
    }) async {
      await openRoom(tester, [_message('a', body: body)]);
      await answer(tester, _page, preview);
    }

    Finder inCard(Finder finder) =>
        find.descendant(of: find.byType(LinkPreviewCard), matching: finder);

    Rect bubbleOf(WidgetTester tester) => tester.getRect(
      find
          .ancestor(
            of: find.byType(LinkPreviewCard),
            matching: find.byWidgetPredicate(
              (widget) =>
                  widget is Container && widget.decoration is BoxDecoration,
            ),
          )
          .first,
    );

    test('a picture goes across the bubble only when it is wide and '
        'landscape', () {
      bool across(int? width, int? height) => LinkPreviewCard.showsWidePicture(
        withPicture(width: width, height: height),
      );

      expect(across(1200, 630), isTrue);
      expect(across(400, 300), isTrue);
      expect(across(520, 400), isTrue);
      expect(across(399, 200), isFalse);
      expect(across(519, 400), isFalse);
      expect(across(800, 800), isFalse);
      expect(across(600, 900), isFalse);
      expect(across(null, 630), isFalse);
      expect(across(1200, null), isFalse);
      expect(across(1200, 0), isFalse);
      expect(
        LinkPreviewCard.showsWidePicture(
          const LinkPreview(url: _page, imageWidth: 1200, imageHeight: 630),
        ),
        isFalse,
      );
    });

    testWidgets('a wide picture fills the bubble from edge to edge at a '
        'fixed ratio before it loads, above two lines of description', (
      tester,
    ) async {
      await show(tester, withPicture(width: 1200, height: 630));

      final picture = inCard(find.byType(MessageImagePreview));
      final shown = tester.widget<MessageImagePreview>(picture);
      final bubble = bubbleOf(tester);
      expect(tester.getRect(picture).left, bubble.left);
      expect(tester.getRect(picture).right, bubble.right);
      expect(shown.width, bubble.width);
      expect(shown.height, closeTo(bubble.width / 1.91, 0.01));
      expect(
        tester.getSize(picture).height,
        closeTo(bubble.width / 1.91, 0.01),
      );
      expect(shown.fit, BoxFit.cover);
      expect(
        tester.getRect(picture).top,
        greaterThan(
          tester
              .getRect(
                find.descendant(
                  of: find.byType(MessageWithLinkPreview),
                  matching: find.byType(MessageText),
                ),
              )
              .bottom,
        ),
      );
      expect(
        tester.getRect(inCard(find.text('Rocket launch'))).top,
        greaterThan(tester.getRect(picture).bottom),
      );
      expect(
        tester.widget<Text>(inCard(find.textContaining('A rocket'))).maxLines,
        2,
      );
      expect(inCard(find.text('S')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a wide picture under a long text is as wide as the bubble', (
      tester,
    ) async {
      await show(
        tester,
        withPicture(width: 1200, height: 630),
        body: '${'A long line of words before the link. ' * 6}$_page',
      );

      final bubble = bubbleOf(tester);
      final picture = tester.getRect(inCard(find.byType(MessageImagePreview)));
      expect(bubble.width, greaterThan(LinkPreviewCard.preferredWidth + 28));
      expect(picture.left, bubble.left);
      expect(picture.right, bubble.right);
    });

    for (final (name, width, height) in [
      ('a square', 800, 800),
      ('a portrait', 600, 900),
      ('a small', 300, 160),
      ('an unmeasured', null, null),
    ]) {
      testWidgets('$name picture is a thumbnail in a strip with one line '
          'each of title, description and domain', (tester) async {
        await show(tester, withPicture(width: width, height: height));

        final shown = tester.widget<MessageImagePreview>(
          inCard(find.byType(MessageImagePreview)),
        );
        expect(shown.width, LinkPreviewCard.thumbnailExtent);
        expect(shown.height, LinkPreviewCard.thumbnailExtent);
        final bubble = bubbleOf(tester);
        final strip = tester.getRect(inCard(find.byType(Material)).first);
        expect(strip.left, bubble.left + 8);
        expect(strip.right, bubble.right - 8);
        for (final line in ['Rocket launch', 'example.org']) {
          expect(tester.widget<Text>(inCard(find.text(line))).maxLines, 1);
        }
        expect(
          tester.widget<Text>(inCard(find.textContaining('A rocket'))).maxLines,
          1,
        );
        expect(inCard(find.text('S')), findsNothing);
      });
    }

    testWidgets('a page without a picture shows its site\'s initial in the '
        'strip', (tester) async {
      await show(tester, _rocket);

      expect(inCard(find.byType(MessageImagePreview)), findsNothing);
      expect(
        tester.getSize(
          find
              .ancestor(
                of: inCard(find.text('S')),
                matching: find.byType(Container),
              )
              .first,
        ),
        const Size.square(LinkPreviewCard.thumbnailExtent),
      );
    });

    testWidgets('the strip is a step from the bubble\'s colour', (
      tester,
    ) async {
      await show(tester, _rocket);

      final colorScheme = Theme.of(tester.element(find.byType(LinkPreviewCard)))
          .colorScheme;
      expect(
        tester.widget<Material>(inCard(find.byType(Material)).first).color,
        colorScheme.surfaceContainerHighest,
      );
    });

    testWidgets('nothing in the card is italic', (tester) async {
      await show(tester, withPicture(width: 1200, height: 630));

      for (final text in tester.widgetList<Text>(inCard(find.byType(Text)))) {
        expect(text.style?.fontStyle, isNot(FontStyle.italic));
      }
    });

    testWidgets('with reduced motion a tap leaves no ripple', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await show(tester, _rocket);

      expect(
        tester.widget<InkWell>(inCard(find.byType(InkWell))).splashFactory,
        NoSplash.splashFactory,
      );
    });
  });

  testWidgets('a page without anything to show has no card', (tester) async {
    await openRoom(tester, [_message('a', body: _page)]);

    await answer(tester, _page, null);

    expect(find.byType(LinkPreviewCard), findsNothing);
  });

  testWidgets('tapping the card opens the page like the link in the text', (
    tester,
  ) async {
    await openRoom(tester, [_message('a', body: _page)]);
    await answer(tester, _page, _rocket);

    await tester.tap(find.byType(LinkPreviewCard));
    await tester.pump();

    expect(browser.opened, [_page]);
  });

  testWidgets('right-clicking the card opens the message menu', (tester) async {
    await openRoom(tester, [_message('a', body: _page)]);
    await answer(tester, _page, _rocket);

    await tester.tap(
      find.byType(LinkPreviewCard),
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(seconds: 1));

    expect(find.text('More'), findsOneWidget);
    expect(browser.opened, isEmpty);
  }, variant: _desktop);

  testWidgets('messages linking to one page ask about it once', (tester) async {
    await openRoom(tester, [
      _message('a', body: 'First $_page'),
      _message('b', body: 'Again $_page'),
    ]);

    expect(asked, [_page]);
    await answer(tester, _page, _rocket);

    expect(find.byType(LinkPreviewCard), findsNWidgets(2));
    expect(asked, [_page]);
  });

  testWidgets('a message in an encrypted room shows no preview and asks '
      'nothing until the user turns it on', (tester) async {
    final settings = await openRoom(tester, [
      _message('a', body: _page),
    ], isEncrypted: true);

    expect(settings.linkPreviewsIn(encrypted: true), isFalse);
    expect(asked, isEmpty);

    await tester.runAsync(
      () => settings.setLinkPreviewsIn(true, encrypted: true),
    );
    await settle(tester);
    expect(asked, [_page]);
    await answer(tester, _page, _rocket);

    expect(find.byType(LinkPreviewCard), findsOneWidget);
  });

  testWidgets('turning previews off in unencrypted rooms asks nothing', (
    tester,
  ) async {
    final settings = await openRoom(tester, [
      _message('a', body: _page),
    ], previewsInUnencryptedRooms: false);

    expect(settings.linkPreviewsIn(encrypted: false), isFalse);
    expect(asked, isEmpty);
    expect(find.byType(LinkPreviewCard), findsNothing);
  });

  testWidgets('a preview the sender bundled is shown without asking', (
    tester,
  ) async {
    await openRoom(tester, [
      _message('a', body: _page, linkPreviews: const [_rocket]),
    ], isEncrypted: true);

    expect(asked, isEmpty);
    expect(find.text('Rocket launch'), findsOneWidget);
  });

  testWidgets('a sender that bundled no previews is not second-guessed', (
    tester,
  ) async {
    await openRoom(tester, [
      _message('a', body: _page, linkPreviews: const []),
    ]);

    expect(asked, isEmpty);
    expect(find.byType(LinkPreviewCard), findsNothing);
  });

  testWidgets('links in quotes, code, spoilers and into Matrix are not '
      'previewed', (tester) async {
    await openRoom(tester, [
      _message(
        'quote',
        body: '> $_page\n\nquoted',
        formattedBody:
            '<blockquote><a href="$_page">quoted</a></blockquote><p>quoted</p>',
      ),
      _message(
        'code',
        body: _page,
        formattedBody: '<pre><code>$_page</code></pre>',
      ),
      _message('inline', body: _page, formattedBody: 'see <code>$_page</code>'),
      _message(
        'spoiler',
        body: _page,
        formattedBody: '<span data-mx-spoiler>$_page</span>',
      ),
      _message('matrix', body: 'https://matrix.to/#/#room:localhost'),
      _message('mxc', body: 'mxc://localhost/picture'),
    ]);

    expect(asked, isEmpty);
  });

  testWidgets('the first link outside a quote is the one previewed', (
    tester,
  ) async {
    await openRoom(tester, [
      _message(
        'a',
        body: 'two links',
        formattedBody:
            '<blockquote><a href="https://example.org/quoted">a</a>'
            '</blockquote><p><a href="https://example.org/first">b</a> '
            '<a href="https://example.org/second">c</a></p>',
      ),
    ]);

    expect(asked, ['https://example.org/first']);
  });

  testWidgets('only text messages show previews', (tester) async {
    await openRoom(tester, [
      _message(
        'photo',
        body: _page,
        content: const ImageContent(
          ChatImage(source: '{"url":"mxc://localhost/photo"}'),
        ),
        linkPreviews: const [_rocket],
      ),
    ]);

    expect(asked, isEmpty);
    expect(find.byType(LinkPreviewCard), findsNothing);
  });

  testWidgets('a message built just out of sight asks nothing', (tester) async {
    await openRoom(tester, [
      _message('old', body: 'https://example.org/old'),
      for (var index = 0; index < 20; index++)
        _message('filler$index', body: 'Message number $index'),
      _message('new', body: _page),
    ]);

    // The list builds a little beyond its edge, so the message is there
    // but not on screen.
    final old = find.textContaining('example.org/old', skipOffstage: false);
    expect(old, findsOneWidget);
    expect(tester.getRect(old).bottom, lessThan(0));
    expect(asked, [_page]);
  });

  testWidgets('a message asks with the room it is in and the setting for '
      'encrypted rooms', (tester) async {
    await openRoom(tester, [_message('a', body: _page)]);

    expect(askedIn, [(roomId: _roomId, inEncryptedRooms: false)]);
  });

  group('the room\'s encryption', () {
    testWidgets('a room the room list has as unencrypted asks without '
        'asking about it', (tester) async {
      await openRoom(tester, [
        _message('a', body: _page),
      ], listed: _summary(isEncrypted: false));

      expect(asked, [_page]);
      expect(native.commandNames, isNot(contains('room_encryption')));
    });

    testWidgets('while unknown, nothing is asked until the homeserver says '
        'the room is encrypted, and then neither', (tester) async {
      final encryption = Completer<bool>();
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false, isEncryptionKnown: false),
        encryption: (args) => encryption.future,
      );

      expect(native.argsOf('room_encryption'), [
        {'roomId': _roomId},
      ]);
      expect(asked, isEmpty);

      encryption.complete(true);
      await settle(tester);

      expect(asked, isEmpty);
      expect(find.byType(LinkPreviewCard), findsNothing);
    });

    testWidgets('while unknown, nothing is asked until the homeserver says '
        'the room is unencrypted', (tester) async {
      final encryption = Completer<bool>();
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false, isEncryptionKnown: false),
        encryption: (args) => encryption.future,
      );
      expect(asked, isEmpty);

      encryption.complete(false);
      await settle(tester);

      expect(asked, [_page]);
    });

    testWidgets('when the homeserver cannot tell, nothing is asked until '
        'sync does', (tester) async {
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false, isEncryptionKnown: false),
        encryption: (args) => _failure,
      );
      await settle(tester);

      expect(native.commandNames, contains('room_encryption'));
      expect(asked, isEmpty);

      native.emitRoom(_summary(isEncrypted: false));
      await settle(tester);

      expect(asked, [_page]);
    });

    testWidgets('a room that turns encrypted with the first thing sync '
        'tells of it loses the preview asked for it', (tester) async {
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false),
        asListed: true,
      );
      await answer(tester, _page, _rocket);
      expect(find.byType(LinkPreviewCard), findsOneWidget);

      native.emitRoom(_summary(isEncrypted: true));
      await settle(tester);

      expect(find.byType(LinkPreviewCard), findsNothing);
    });

    testWidgets('a room whose encryption sync no longer knows, as the first '
        'thing it tells of it, loses the preview asked for it', (tester) async {
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false),
        asListed: true,
        encryption: (args) => Completer<bool>().future,
      );
      await answer(tester, _page, _rocket);
      expect(find.byType(LinkPreviewCard), findsOneWidget);

      native.emitRoom(_summary(isEncrypted: false, isEncryptionKnown: false));
      await settle(tester);

      expect(find.byType(LinkPreviewCard), findsNothing);
    });

    testWidgets('a room rejoined after it was known as unencrypted asks '
        'nothing until its encryption is known again', (tester) async {
      final encryption = Completer<bool>();
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false),
        encryption: (args) => encryption.future,
      );
      expect(asked, [_page]);
      await answer(tester, _page, _rocket);

      native.emitRoom(_summary(isEncrypted: false, isEncryptionKnown: false));
      await settle(tester);
      const later = 'https://example.org/later';
      timeline.replaceMessages([
        _message('a', body: _page),
        _message('b', body: later),
      ]);
      await settle(tester);

      expect(native.commandNames, contains('room_encryption'));
      expect(asked, [_page]);

      encryption.complete(true);
      await settle(tester);

      expect(asked, [_page]);
    });
    testWidgets('what the homeserver said goes once sync tells, so that a '
        'room rejoined is asked about anew', (tester) async {
      final encryptions = [Future.value(false), Completer<bool>().future];
      await openRoom(
        tester,
        [_message('a', body: _page)],
        listed: _summary(isEncrypted: false, isEncryptionKnown: false),
        encryption: (args) => encryptions.removeAt(0),
      );
      expect(asked, [_page]);
      await answer(tester, _page, _rocket);

      native.emitRoom(_summary(isEncrypted: false));
      await settle(tester);
      native.emitRoom(_summary(isEncrypted: false, isEncryptionKnown: false));
      await settle(tester);
      const later = 'https://example.org/later';
      timeline.replaceMessages([
        _message('a', body: _page),
        _message('b', body: later),
      ]);
      await settle(tester);

      expect(native.argsOf('room_encryption'), hasLength(2));
      expect(asked, [_page]);
    });
  });

  group('the address', () {
    test('a link with credentials or to a local address is not previewed', () {
      for (final url in [
        'https://alice:secret@example.org/path',
        'https://alice@example.org/path',
        'http://localhost:8008/admin',
        'http://LocalHost./admin',
        'http://router.localhost/',
        'http://127.0.0.1/',
        'http://127.1/',
        'http://2130706433/',
        'http://0x7f000001/',
        'http://0177.0.0.1/',
        'http://0.0.0.0/',
        'http://10.1.2.3/',
        'http://172.16.0.1/',
        'http://192.168.1.10/private',
        'http://169.254.169.254/latest/meta-data',
        'http://100.64.0.1/',
        'http://255.255.255.255/',
        'http://[::1]/',
        'http://[::]/',
        'http://[fc00::1]/',
        'http://[fd12:3456::1]/',
        'http://[fe80::1]/',
        'http://[::ffff:192.168.1.10]/',
        'http://[::ffff:7f00:1]/',
        'http://999.1.1.1/',
      ]) {
        expect(previewableLinkOf('see $url', null), isNull, reason: url);
        expect(
          previewableLinkOf(url, '<a href="$url">a page</a>'),
          isNull,
          reason: url,
        );
      }
    });

    test('a link to a public address is previewed', () {
      for (final url in [
        'https://example.org/path',
        'http://93.184.215.14/',
        'http://[2606:4700::1111]/',
        'https://localhost.example.org/',
        'https://172.32.0.1/',
        'https://2001.example/',
      ]) {
        expect(
          previewableLinkOf(url, '<a href="$url">a page</a>'),
          url,
          reason: url,
        );
      }
    });

    testWidgets('a message linking to a local address asks nothing', (
      tester,
    ) async {
      await openRoom(tester, [
        _message('a', body: 'http://192.168.1.10/private'),
        _message('b', body: 'https://alice:secret@example.org/path'),
      ]);

      expect(asked, isEmpty);
    });
  });

  group('answers that age', () {
    testWidgets('a message shown again while its answer holds shows it '
        'without asking', (tester) async {
      final settings = await openRoom(tester, [_message('a', body: _page)]);
      await answer(tester, _page, _rocket, holds: const Duration(hours: 1));

      await tester.pumpWidget(const SizedBox());
      now = now.add(const Duration(minutes: 59));
      await tester.pumpWidget(chatRoom(settings));
      await settle(tester);

      expect(asked, [_page]);
      expect(find.text('Rocket launch'), findsOneWidget);
    });

    testWidgets('a message shown again after its answer stopped holding asks '
        'again', (tester) async {
      final settings = await openRoom(tester, [_message('a', body: _page)]);
      await answer(tester, _page, null, holds: const Duration(hours: 1));

      await tester.pumpWidget(const SizedBox());
      now = now.add(const Duration(minutes: 61));
      answers.remove(_page);
      await tester.pumpWidget(chatRoom(settings));
      await settle(tester);

      expect(asked, [_page, _page]);
      await answer(tester, _page, _rocket);
      expect(find.text('Rocket launch'), findsOneWidget);
    });
    testWidgets('a message still on screen when its answer stops holding asks '
        'again once it is drawn anew', (tester) async {
      final settings = await openRoom(tester, [_message('a', body: _page)]);
      await answer(tester, _page, _rocket, holds: const Duration(hours: 1));

      now = now.add(const Duration(hours: 2));
      answers.remove(_page);
      await tester.runAsync(
        () => settings.setLinkPreviewsIn(true, encrypted: true),
      );
      await settle(tester);

      expect(asked, [_page, _page]);
      expect(find.text('Rocket launch'), findsOneWidget);
      await answer(
        tester,
        _page,
        const LinkPreview(url: _page, title: 'Rocket landed'),
      );
      expect(find.text('Rocket landed'), findsOneWidget);
    });
  });

  group('previews the sender bundled', () {
    testWidgets('a preview bundled for a link in code, a spoiler or a quote '
        'is not shown', (tester) async {
      await openRoom(tester, [
        _message(
          'code',
          body: _page,
          formattedBody: '<pre><code>$_page</code></pre>',
          linkPreviews: const [_rocket],
        ),
        _message(
          'inline',
          body: _page,
          formattedBody: 'see <code>$_page</code>',
          linkPreviews: const [_rocket],
        ),
        _message(
          'spoiler',
          body: _page,
          formattedBody: '<span data-mx-spoiler>$_page</span>',
          linkPreviews: const [_rocket],
        ),
        _message(
          'quote',
          body: '> $_page\n\nquoted',
          formattedBody:
              '<blockquote><a href="$_page">quoted</a></blockquote>'
              '<p>quoted</p>',
          linkPreviews: const [_rocket],
        ),
      ]);

      expect(find.byType(LinkPreviewCard), findsNothing);
      expect(asked, isEmpty);
    });

    testWidgets('a preview bundled for another page than the one previewed '
        'is not shown, and the page is asked about as without one', (
      tester,
    ) async {
      const other = LinkPreview(
        url: 'https://example.org/other',
        title: 'Another page',
      );
      await openRoom(tester, [
        _message('a', body: 'Look: $_page', linkPreviews: const [other]),
      ]);

      expect(find.text('Another page'), findsNothing);
      expect(asked, [_page]);
      await answer(tester, _page, _rocket);
      expect(find.text('Rocket launch'), findsOneWidget);
      await tester.tap(find.byType(LinkPreviewCard));
      await tester.pump();
      expect(browser.opened, [_page]);
    });

    testWidgets('a preview bundled for another page in an encrypted room '
        'shows nothing and asks nothing by default', (tester) async {
      await openRoom(tester, [
        _message(
          'a',
          body: 'Look: $_page',
          linkPreviews: const [
            LinkPreview(url: 'https://example.org/other', title: 'Other'),
          ],
        ),
      ], isEncrypted: true);

      expect(find.byType(LinkPreviewCard), findsNothing);
      expect(asked, isEmpty);
    });

    testWidgets('of several bundled previews the one of the page previewed '
        'is shown', (tester) async {
      await openRoom(tester, [
        _message(
          'a',
          body: 'https://example.org/first and $_page',
          formattedBody:
              '<code>https://example.org/first</code> and '
              '<a href="$_page">rocket</a>',
          linkPreviews: const [
            LinkPreview(url: 'https://example.org/first', title: 'First'),
            _rocket,
          ],
        ),
      ], isEncrypted: true);

      expect(find.text('First'), findsNothing);
      expect(find.text('Rocket launch'), findsOneWidget);
      expect(asked, isEmpty);
    });
  });

  group('pictures', () {
    // Each test has a picture of its own, as the pictures earlier tests
    // asked for stay in memory.
    String pictureNamed(String name) => '{"url":"mxc://localhost/$name"}';
    LinkPreview picturedWith(String picture) => LinkPreview(
      url: 'https://example.org/old',
      title: 'Old rocket',
      imageSource: picture,
    );

    List<ChatMessage> oldMessageOutOfSight({List<LinkPreview>? bundled}) => [
      _message('old', body: 'https://example.org/old', linkPreviews: bundled),
      for (var index = 0; index < 20; index++)
        _message('filler$index', body: 'Message number $index'),
      _message('new', body: 'Nothing to see'),
    ];

    Finder oldThumbnail() => find.descendant(
      of: find.byType(LinkPreviewCard, skipOffstage: false),
      matching: find.byType(MessageImagePreview, skipOffstage: false),
    );

    testWidgets('a bundled preview built just out of sight loads no picture', (
      tester,
    ) async {
      final picture = pictureNamed('bundled-out-of-sight');
      await openRoom(
        tester,
        oldMessageOutOfSight(bundled: [picturedWith(picture)]),
      );

      expect(oldThumbnail(), findsOneWidget);
      expect(tester.getRect(oldThumbnail()).bottom, lessThan(0));
      expect(
        tester.widget<MessageImagePreview>(oldThumbnail()).copy,
        TimelineImageCopy.none,
      );
      expect(imagesAsked(), isNot(contains(picture)));

      await tester.drag(find.byType(Scrollable).first, const Offset(0, 600));
      await settle(tester);

      expect(imagesAsked(), contains(picture));
    });

    testWidgets('a preview answered before, built just out of sight, loads '
        'no picture', (tester) async {
      final picture = pictureNamed('answered-out-of-sight');
      final pictured = picturedWith(picture);
      final answered = LinkPreviews.instance.request(
        _roomId,
        pictured.url,
        inEncryptedRooms: false,
      );
      answers[pictured.url]!.complete(
        LinkPreviewAnswer(
          preview: pictured,
          freshUntil: now.add(const Duration(hours: 24)),
        ),
      );
      await answered;
      asked.clear();

      await openRoom(tester, oldMessageOutOfSight());

      expect(oldThumbnail(), findsOneWidget);
      expect(tester.getRect(oldThumbnail()).bottom, lessThan(0));
      expect(imagesAsked(), isNot(contains(picture)));
      expect(asked, isEmpty);

      await tester.drag(find.byType(Scrollable).first, const Offset(0, 600));
      await settle(tester);

      expect(imagesAsked(), contains(picture));
    });
  });
}
