import 'dart:ui' show Locale;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/image_pack.dart';

final l10n = lookupAppLocalizations(const Locale('en'));

void main() {
  group('ChatMessageReaction', () {
    test('decodes the shortcode of an image reaction', () {
      final reaction = ChatMessageReaction.fromJson({
        'key': 'mxc://localhost/party',
        'shortcode': ':party:',
        'count': 2,
        'isMe': true,
        'isHighlighted': false,
      });

      expect(reaction.isImage, isTrue);
      expect(reaction.shortcode, ':party:');
      expect(reaction.label(l10n), ':party:');
      expect(reaction.count, 2);
      expect(reaction.isMe, isTrue);
    });

    test('treats a missing shortcode as absent', () {
      final reaction = ChatMessageReaction.fromJson({
        'key': 'mxc://localhost/anon',
        'count': 1,
        'isMe': false,
        'isHighlighted': false,
      });

      expect(reaction.shortcode, isNull);
      expect(reaction.label(l10n), 'Custom emoji');
    });

    test('wraps a bare shortcode in colons for display', () {
      const reaction = ChatMessageReaction(
        key: 'mxc://localhost/cool',
        shortcode: 'cool',
        count: 1,
      );

      expect(reaction.label(l10n), ':cool:');
    });

    test('labels emoji reactions with the emoji itself', () {
      const reaction = ChatMessageReaction(
        key: '👍',
        shortcode: ':ignored:',
        count: 1,
      );

      expect(reaction.isImage, isFalse);
      expect(reaction.label(l10n), '👍');
    });
  });

  group('ImagePack.emoticonsMatching', () {
    const pack = ImagePack(
      id: 'lab',
      source: ImagePackSource.room,
      displayName: 'Lab Emotes',
      images: [
        ImagePackImage(shortcode: 'party', url: 'mxc://localhost/party'),
        ImagePackImage(shortcode: 'Blob_Wave', url: 'mxc://localhost/wave'),
        ImagePackImage(
          shortcode: 'party_sticker',
          url: 'mxc://localhost/sticker',
          isEmoticon: false,
        ),
      ],
    );

    List<String> shortcodes(String query) =>
        pack.emoticonsMatching(query).map((image) => image.shortcode).toList();

    test('lists every emoticon for an empty query', () {
      expect(shortcodes('  '), ['party', 'Blob_Wave']);
    });

    test('matches shortcode substrings ignoring case and colons', () {
      expect(shortcodes('WAVE'), ['Blob_Wave']);
      expect(shortcodes(':party:'), ['party']);
      expect(shortcodes(':par'), ['party']);
    });

    test('leaves out sticker-only images and non-matches', () {
      expect(shortcodes('sticker'), isEmpty);
      expect(shortcodes('fire'), isEmpty);
    });
  });
}
