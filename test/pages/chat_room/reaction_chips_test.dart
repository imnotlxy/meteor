import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/widgets/mxc_image.dart';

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
  (widget) => widget is Tooltip && widget.message == message,
);

void main() {
  late List<(String, String?)> reacted;
  late Future<Uint8List?> Function(String url, int extent, bool original)
  originalFetcher;

  setUp(() {
    reacted = [];
    originalFetcher = MxcImageCache.instance.fetcher;
  });

  tearDown(() => MxcImageCache.instance.fetcher = originalFetcher);

  Widget buildChips(List<ChatMessageReaction> reactions) {
    return MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(
        body: Center(
          child: messageReactionChipsForTesting(
            reactions: reactions,
            onReact: (key, {shortcode}) => reacted.add((key, shortcode)),
          ),
        ),
      ),
    );
  }

  testWidgets('shows an image reaction as its image with the count', (
    tester,
  ) async {
    MxcImageCache.instance.fetcher = (url, extent, original) async =>
        _transparentPng;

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
    MxcImageCache.instance.fetcher = (url, extent, original) =>
        url.endsWith('loading') ? pending.future : Future.value(null);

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
    MxcImageCache.instance.fetcher = (url, extent, original) async => null;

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
    MxcImageCache.instance.fetcher = (url, extent, original) async => null;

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
}
