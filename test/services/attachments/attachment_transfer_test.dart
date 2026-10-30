import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/attachments/attachment_transfer.dart';
import 'package:meteor/services/attachments/file_transfer.dart';

void main() {
  group('classifyClipboard', () {
    test('an image becomes an attachment', () {
      final content = classifyClipboard({
        'kind': 'image',
        'mimeType': 'image/png',
        'bytes': Uint8List.fromList([137, 80, 78, 71]),
      });
      expect(content, isA<ClipboardImage>());
      expect((content as ClipboardImage).mimeType, 'image/png');
      expect(content.bytes, hasLength(4));
    });

    test('no answer or nothing attachable pastes text', () {
      expect(classifyClipboard(null), isA<ClipboardText>());
      expect(classifyClipboard({'kind': 'other'}), isA<ClipboardText>());
    });

    test('an image that could not be read is a failure, not text', () {
      expect(
        classifyClipboard({
          'kind': 'image',
          'mimeType': 'image/png',
          'bytes': Uint8List(0),
        }),
        isA<ClipboardImageFailure>().having(
          (failure) => failure.error,
          'error',
          ClipboardImageError.unreadable,
        ),
      );
      for (final error in ClipboardImageError.values) {
        expect(
          classifyClipboard({'kind': 'imageError', 'error': error.name}),
          isA<ClipboardImageFailure>().having(
            (failure) => failure.error,
            'error',
            error,
          ),
        );
      }
      expect(
        classifyClipboard({'kind': 'imageError'}),
        isA<ClipboardImageFailure>(),
      );
    });

    test('copied local files become attachments', () {
      final content = classifyClipboard({
        'kind': 'files',
        'uriList': 'file:///home/me/report.pdf\r\n',
      });
      expect(content, isA<ClipboardFiles>());
      expect(resolveTransferPaths((content as ClipboardFiles).files).paths, [
        '/home/me/report.pdf',
      ]);
    });

    test('a portal key that could not be resolved still opens the preview', () {
      final content = classifyClipboard({
        'kind': 'files',
        'portalError': 'failed',
      });
      expect(content, isA<ClipboardFiles>());
    });

    test('a copied web link pastes as text', () {
      expect(
        classifyClipboard({
          'kind': 'files',
          'uriList': 'https://example.org/page\n',
        }),
        isA<ClipboardText>(),
      );
    });
  });
}
