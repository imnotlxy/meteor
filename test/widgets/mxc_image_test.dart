import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/mxc_image.dart';

void main() {
  late MxcImageFetcher realFetcher;

  setUp(() {
    realFetcher = MxcImageCache.instance.fetcher;
    MediaByteCache.instance.clear();
  });

  tearDown(() {
    MxcImageCache.instance.fetcher = realFetcher;
    MediaByteCache.instance.clear();
  });

  testWidgets('a small emoticon copy is never shown at a larger size', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final requestedExtents = <int>[];
    final bytesByExtent = <int, Uint8List>{};
    MxcImageCache.instance.fetcher =
        (url, extent, {required original, required refetch}) async {
          requestedExtents.add(extent);
          return bytesByExtent[extent] = Uint8List.fromList([extent]);
        };

    Future<void> pumpImage(double height) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MxcImage(url: 'mxc://localhost/emote', height: height),
        ),
      );
      await tester.pump();
    }

    Uint8List shownBytes() =>
        ((tester.widget<Image>(find.byType(Image)).image) as MemoryImage).bytes;

    await pumpImage(16);
    expect(requestedExtents, [32]);
    expect(shownBytes(), same(bytesByExtent[32]));

    await pumpImage(128);
    expect(requestedExtents, [32, 128]);
    expect(shownBytes(), same(bytesByExtent[128]));

    await pumpImage(64);
    expect(requestedExtents, [32, 128], reason: 'the larger copy serves it');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tapping a broken image downloads it again', (tester) async {
    var fetches = 0;
    Uint8List? nextResult;
    MxcImageCache
        .instance
        .fetcher = (url, extent, {required original, required refetch}) async {
      fetches++;
      return nextResult ??
          (throw const HubException('missing', code: HubErrorCode.notFound));
    };

    await tester.pumpWidget(
      const MaterialApp(
        home: Center(
          child: MxcImage(
            url: 'mxc://localhost/inline',
            height: 32,
            retriesOnTap: true,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);

    nextResult = Uint8List.fromList([1, 2, 3]);
    await tester.tap(find.byType(MxcImage));
    await tester.pump();
    await tester.pump();

    expect(fetches, 2);
    expect(find.byType(Image), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
