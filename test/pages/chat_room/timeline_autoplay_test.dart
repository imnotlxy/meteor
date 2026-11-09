import 'dart:io';

import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/media/message_media.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/widgets/message_image_preview.dart';

import '../../support/media_previews.dart';

const _roomId = '!room:localhost';

ChatMessage _image(String id, {String mimeType = 'image/gif'}) => ChatMessage(
  id: id,
  senderId: '@a:localhost',
  senderName: 'A',
  body: '',
  content: ImageContent(
    ChatImage(
      source: '{"url":"mxc://localhost/$id"}',
      mimeType: mimeType,
      size: 4096,
      width: 240,
      height: 180,
    ),
  ),
  timestamp: DateTime(2026),
);

void main() {
  showMediaPreviews();
  final repository = MessageImageRepository.instance;
  final originalFetcher = repository.fetcher;
  late List<({bool original, bool animated})> fetches;

  setUp(() {
    MediaByteCache.instance.clear();
    fetches = [];
    repository.fetcher =
        ({
          required roomId,
          required imageSource,
          required imageThumbnailSource,
          required width,
          required height,
          required original,
          required animated,
          required refetch,
        }) async {
          fetches.add((original: original, animated: animated));
          return null;
        };
  });
  tearDown(() => repository.fetcher = originalFetcher);

  Future<AppSettingsController> pump(
    WidgetTester tester,
    List<ChatMessage> messages, {
    bool autoplay = true,
    bool disableAnimations = false,
    ValueChanged<ChatMessage>? onOpenImage,
  }) async {
    final dataDir = Directory.systemTemp.createTempSync('meteor_autoplay');
    addTearDown(() => dataDir.deleteSync(recursive: true));
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    if (!autoplay) {
      await tester.runAsync(() => settings.setAutoplayAnimations(false));
    }
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: disableAnimations),
            child: child!,
          ),
          home: Scaffold(
            body: SizedBox(
              height: 400,
              child: ListView(
                scrollCacheExtent: const ScrollCacheExtent.pixels(2000),
                children: [
                  for (final message in messages)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 300),
                      child: imageMessageContentForTesting(
                        roomId: _roomId,
                        message: message,
                        onOpenImage: onOpenImage,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    return settings;
  }

  MessageImagePreview previewOf(WidgetTester tester, String id) =>
      tester.widget<MessageImagePreview>(
        find.byWidgetPredicate(
          (widget) =>
              widget is MessageImagePreview && widget.imageSource.contains(id),
          skipOffstage: false,
        ),
      );

  testWidgets('a small GIF fetches its original and plays on screen', (
    tester,
  ) async {
    await pump(tester, [_image('gif')]);

    final preview = previewOf(tester, 'gif');
    expect(preview.copy, TimelineImageCopy.original);
    expect(preview.playsAnimation, isTrue);
    expect(fetches, [(original: true, animated: false)]);
    expect(find.bySemanticsLabel('Play animation'), findsNothing);
  });

  testWidgets('a still image keeps the thumbnail', (tester) async {
    await pump(tester, [_image('jpeg', mimeType: 'image/jpeg')]);

    expect(previewOf(tester, 'jpeg').copy, TimelineImageCopy.thumbnail);
    expect(fetches, [(original: false, animated: false)]);
  });

  testWidgets('an animation off screen is paused', (tester) async {
    await pump(tester, [_image('first'), _image('second')]);

    expect(previewOf(tester, 'first').playsAnimation, isTrue);
    expect(
      previewOf(tester, 'second').playsAnimation,
      isFalse,
      reason: 'built beyond the viewport but not shown',
    );

    await tester.drag(find.byType(ListView), const Offset(0, -500));
    await tester.pump();
    await tester.pump();

    expect(previewOf(tester, 'first').playsAnimation, isFalse);
    expect(previewOf(tester, 'second').playsAnimation, isTrue);
  });

  for (final (name, autoplay, disableAnimations) in [
    ('with autoplay off', false, false),
    ('under reduce motion', true, true),
  ]) {
    testWidgets('$name an animation holds still until tapped', (tester) async {
      final opened = <ChatMessage>[];
      await pump(
        tester,
        [_image('gif')],
        autoplay: autoplay,
        disableAnimations: disableAnimations,
        onOpenImage: opened.add,
      );

      expect(previewOf(tester, 'gif').playsAnimation, isFalse);
      expect(find.bySemanticsLabel('Play animation'), findsOneWidget);

      await tester.tap(find.byType(MessageImagePreview));
      await tester.pump();

      expect(opened, isEmpty, reason: 'the first tap plays it');
      expect(previewOf(tester, 'gif').playsAnimation, isTrue);
      expect(find.bySemanticsLabel('Play animation'), findsNothing);

      await tester.tap(find.byType(MessageImagePreview));
      expect(opened, hasLength(1));
    });
  }
}
