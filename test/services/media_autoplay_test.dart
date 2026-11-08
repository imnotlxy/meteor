import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/media_autoplay.dart';

ChatMessage _video({
  Duration? duration,
  bool loops = false,
  int? size = 512 * 1024,
}) => ChatMessage(
  id: r'$video',
  senderId: '@a:localhost',
  senderName: 'A',
  body: '',
  content: VideoContent(
    ChatMediaFile(
      source: 'mxc://localhost/clip',
      name: 'clip.mp4',
      mimeType: 'video/mp4',
      size: size,
    ),
    ChatMessageVideo(duration: duration, loops: loops),
  ),
  timestamp: DateTime(2026),
);

void main() {
  const limit = MediaAutoplay.maxUntappedDownloadBytes;

  group('image copy', () {
    TimelineImageCopy copyFor(
      String? mimeType, {
      bool? isAnimated,
      int? size,
      bool isEncrypted = false,
      bool hasAttachedThumbnail = false,
    }) => MediaAutoplay.imageCopyFor(
      mimeType: mimeType,
      isAnimated: isAnimated,
      size: size,
      isEncrypted: isEncrypted,
      hasAttachedThumbnail: hasAttachedThumbnail,
    );

    test('still images keep using the server thumbnail', () {
      expect(copyFor('image/jpeg', size: 1000), TimelineImageCopy.thumbnail);
      expect(copyFor('image/png', size: 1000), TimelineImageCopy.thumbnail);
      expect(copyFor(null, size: 1000), TimelineImageCopy.thumbnail);
    });

    test('GIFs and WebPs up to the limit fetch the original', () {
      expect(copyFor('image/gif', size: 1000), TimelineImageCopy.original);
      expect(copyFor('IMAGE/WEBP', size: limit), TimelineImageCopy.original);
      expect(
        copyFor('image/gif; charset=binary', size: 1000),
        TimelineImageCopy.original,
      );
    });

    test('larger or unsized ones ask for an animated thumbnail', () {
      expect(
        copyFor('image/gif', size: limit + 1),
        TimelineImageCopy.animatedThumbnail,
      );
      expect(copyFor('image/gif'), TimelineImageCopy.animatedThumbnail);
    });

    test('large encrypted ones fetch only an attached thumbnail', () {
      expect(
        copyFor(
          'image/gif',
          size: limit + 1,
          isEncrypted: true,
          hasAttachedThumbnail: true,
        ),
        TimelineImageCopy.animatedThumbnail,
      );
      expect(
        copyFor('image/gif', size: limit + 1, isEncrypted: true),
        TimelineImageCopy.none,
      );
      expect(copyFor('image/gif', isEncrypted: true), TimelineImageCopy.none);
      expect(
        copyFor('image/gif', size: 1000, isEncrypted: true),
        TimelineImageCopy.original,
      );
      expect(
        copyFor('image/jpeg', size: limit + 1, isEncrypted: true),
        TimelineImageCopy.thumbnail,
      );
    });

    test('the sender\'s MSC4230 flag overrides the mimetype', () {
      expect(
        copyFor('image/gif', isAnimated: false, size: 1000),
        TimelineImageCopy.thumbnail,
      );
      expect(
        copyFor('image/png', isAnimated: true, size: 1000),
        TimelineImageCopy.original,
      );
    });

    test('the limit is a fraction of the in-memory image budget', () {
      expect(limit, lessThan(96 * 1024 * 1024));
      expect(limit, greaterThan(0));
    });
  });

  group('short video', () {
    test('loops when short enough', () {
      expect(
        MediaAutoplay.loopsInline(_video(duration: const Duration(seconds: 3))),
        isTrue,
      );
      expect(
        MediaAutoplay.loopsInline(
          _video(duration: MediaAutoplay.maxLoopingVideoDuration),
        ),
        isTrue,
      );
    });

    test('does not loop when longer or of unknown length', () {
      expect(
        MediaAutoplay.loopsInline(
          _video(
            duration:
                MediaAutoplay.maxLoopingVideoDuration +
                const Duration(milliseconds: 1),
          ),
        ),
        isFalse,
      );
      expect(MediaAutoplay.loopsInline(_video()), isFalse);
    });

    test('loops at any length when the sender marks it as a GIF', () {
      expect(
        MediaAutoplay.loopsInline(
          _video(duration: const Duration(minutes: 1), loops: true),
        ),
        isTrue,
      );
      expect(MediaAutoplay.loopsInline(_video(loops: true)), isTrue);
    });

    test('never downloads an unsized or large file on its own', () {
      expect(
        MediaAutoplay.loopsInline(
          _video(duration: const Duration(seconds: 3), size: null),
        ),
        isFalse,
      );
      expect(
        MediaAutoplay.loopsInline(_video(loops: true, size: limit + 1)),
        isFalse,
      );
    });
  });
}
