import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/message_image_repository.dart';

import '../../support/silent_native.dart';

void main() {
  useSilentNative();
  const roomId = '!gallery-previews:test';
  final policy = MediaPreviewPolicy.instance;
  final repository = MessageImageRepository.instance;
  final originalFetcher = repository.fetcher;
  late List<String> fetched;

  setUp(() {
    MediaByteCache.instance.clear();
    fetched = [];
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
          fetched.add(imageSource);
          return null;
        };
    policy.config.value = const MediaPreviewConfig();
  });

  tearDown(() {
    repository.fetcher = originalFetcher;
    policy.clear();
  });

  testWidgets('an open gallery follows settings that tighten, but keeps the '
      'image it was opened on', (tester) async {
    tester.view.physicalSize = const Size(1600, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // What opening the gallery on the first image does.
    policy.reveal('0');
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        home: imageGalleryForTesting(roomId: roomId, imageCount: 2),
      ),
    );
    await tester.pump();
    Future<void> page(IconData chevron) async {
      await tester.tap(find.byIcon(chevron), warnIfMissed: false);
      await tester.pumpAndSettle();
    }

    await page(Icons.chevron_right);
    expect(find.text('Show image'), findsNothing);
    expect(fetched.where((source) => source.endsWith('/1')), isNotEmpty);

    policy.config.value = const MediaPreviewConfig(
      mediaPreviews: MediaPreviewMode.off,
    );
    policy.takeRooms(const [
      RoomSummary(id: roomId, name: 'Room', showsMediaPreviews: false),
    ]);
    await tester.pump();

    expect(find.text('Show image'), findsOneWidget);
    final edit = find.ancestor(
      of: find.byIcon(Icons.edit_outlined),
      matching: find.byType(IconButton),
    );
    expect(tester.widget<IconButton>(edit).onPressed, isNull);

    await page(Icons.chevron_left);
    expect(find.text('Show image'), findsNothing);
    expect(tester.widget<IconButton>(edit).onPressed, isNotNull);

    await page(Icons.chevron_right);
    fetched.clear();
    await tester.tap(find.text('Show image'));
    await tester.pump();
    expect(find.text('Show image'), findsNothing);
    expect(fetched.where((source) => source.endsWith('/1')), isNotEmpty);
  });
}
