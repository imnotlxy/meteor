import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/pages/chat_room/emoji_completion.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/shortcodes.dart';

/// The query at the cursor, which is at `|` if [text] has one and at the
/// end otherwise.
ShortcodeQuery? _queryIn(
  String text, {
  List<FormatSpan> spans = const [],
  bool markdown = true,
}) {
  final cursor = text.contains('|') ? text.indexOf('|') : text.length;
  return shortcodeQueryAt(
    FormattedText(text.replaceFirst('|', ''), spans),
    cursor,
    markdown: markdown,
  );
}

List<String> _emojiFor(String query, {List<String> recent = const []}) => [
  for (final suggestion in emojiSuggestions(query, recent: recent))
    switch (suggestion) {
      StandardEmojiSuggestion(:final entry) => entry.emoji,
      CustomEmojiSuggestion(:final shortcode) => ':$shortcode:',
    },
];

const _blob = ImagePackImage(
  shortcode: 'blobcat',
  url: 'mxc://localhost/blobcat',
  isSticker: false,
);

const _packs = [
  ImagePack(
    id: 'user',
    source: ImagePackSource.user,
    displayName: 'My pack',
    images: [
      _blob,
      ImagePackImage(
        shortcode: 'sticker_only',
        url: 'mxc://localhost/sticker',
        isEmoticon: false,
      ),
    ],
  ),
  ImagePack(
    id: 'room',
    source: ImagePackSource.room,
    displayName: 'Room pack',
    images: [
      ImagePackImage(
        shortcode: 'smilecat',
        url: 'mxc://localhost/smilecat',
        isSticker: false,
      ),
      ImagePackImage(
        shortcode: 'blobcat',
        url: 'mxc://localhost/other-blobcat',
        isSticker: false,
      ),
    ],
  ),
];

void main() {
  group('a shortcode query', () {
    test('starts with a colon and two characters', () {
      expect(_queryIn(':s'), isNull);
      expect(_queryIn(':sm'), (start: 0, query: 'sm'));
      expect(_queryIn('hi :smi'), (start: 3, query: 'smi'));
      expect(_queryIn('hi\n:+1'), (start: 3, query: '+1'));
      expect(_queryIn('(:smi'), (start: 1, query: 'smi'));
      expect(_queryIn('😀:smi'), (start: 2, query: 'smi'));
      expect(_queryIn('hi :笑脸'), (start: 3, query: '笑脸'));
    });

    test('is not right after a word, a time or in a URL', () {
      expect(_queryIn('a:bc'), isNull);
      expect(_queryIn('12:30'), isNull);
      expect(_queryIn('https://x:80'), isNull);
      expect(_queryIn('see https://example.com/:path'), isNull);
      expect(_queryIn('std::string'), isNull);
    });

    test('ends at whitespace and punctuation', () {
      expect(_queryIn(':smile now'), isNull);
      expect(_queryIn(':smile:'), isNull);
      expect(_queryIn(':-)'), isNull);
      expect(_queryIn(':smile:sm'), isNull);
    });

    test('may follow a complete shortcode', () {
      expect(_queryIn(':blobcat::sm'), (start: 9, query: 'sm'));
      expect(_queryIn('a:b::sm'), isNull);
    });

    test('is not where Markdown makes code or links', () {
      expect(_queryIn('``a ` :smi| b``'), isNull);
      expect(_queryIn('``a ` :smi'), isNull);
      expect(_queryIn('~~~\n:smi'), isNull);
      expect(_queryIn('~~~\ncode\n~~~\n:smi'), (start: 13, query: 'smi'));
      expect(_queryIn('`one\n:smi| two`'), isNull);
      expect(_queryIn('[see :smi|](https://example.com)'), isNull);
      expect(_queryIn('[see](<https://example.com/ :smi|>)'), isNull);
      expect(_queryIn('[see :smi'), (start: 5, query: 'smi'));
      expect(_queryIn('a\n\n`b\n\n:smi'), (start: 7, query: 'smi'));
    });

    test('ignores Markdown when it is off', () {
      expect(_queryIn('`:smi', markdown: false), (start: 1, query: 'smi'));
    });

    test('is not inside code or links', () {
      expect(_queryIn('`:smi'), isNull);
      expect(_queryIn('`a` :smi'), (start: 4, query: 'smi'));
      expect(_queryIn('```\n:smi'), isNull);
      expect(_queryIn('```\ncode\n```\n:smi'), (start: 13, query: 'smi'));
      expect(
        _queryIn(':smi', spans: const [FormatSpan(TextFormat.code, 0, 4)]),
        isNull,
      );
      expect(
        _queryIn(
          'x :smi',
          spans: const [FormatSpan(TextFormat.link, 0, 6, url: 'https://x')],
        ),
        isNull,
      );
    });
  });

  group('a completed shortcode', () {
    ShortcodeToken? completed(String text) =>
        completedShortcodeBefore(FormattedText(text), text.length);

    test('is the colon-wrapped word before the cursor', () {
      expect(completed('hi :blobcat:'), (
        start: 3,
        end: 12,
        shortcode: 'blobcat',
      ));
      expect(completed(':a::b:'), (start: 3, end: 6, shortcode: 'b'));
      expect(completed('hi :blobcat'), isNull);
      expect(completed('12:30:'), isNull);
      expect(completed('`:blobcat:'), isNull);
      expect(completed('``x ` :thumbs_up:'), isNull);
      expect(completed('~~~\n:thumbs_up:'), isNull);
      expect(completed('[see :thumbs_up:'), (
        start: 5,
        end: 16,
        shortcode: 'thumbs_up',
      ));
    });

    test('tokens are found throughout the text', () {
      expect(
        shortcodeTokensIn(':a: x:b: :c::d: `:e:`').map((t) => t.shortcode),
        ['a', 'c', 'd', 'e'],
      );
    });
  });

  group('suggestions', () {
    test('rank the shortcode prefix before keyword and word matches', () {
      final smi = _emojiFor('smi');
      expect(smi, hasLength(maxEmojiSuggestions));
      expect(smi.first, '😊', reason: 'the first smiling face of the picker');
      expect(_emojiFor('thumbs_up').first, '👍');
      expect(_emojiFor('+1').first, '👍');
      expect(_emojiFor('cat').first, '🐈');
    });

    test('rank recently used emoji higher among equal matches', () {
      expect(_emojiFor('smi', recent: ['😏']).first, '😏');
      expect(_emojiFor('smi', recent: ['👍🏽', '😏']).first, '😏');
      expect(
        _emojiFor('thumbs_up', recent: ['😏']).first,
        '👍',
        reason: 'an exact shortcode beats a recent prefix match',
      );
    });

    test('include emoticons of the packs, each shortcode once', () {
      final suggestions = emojiSuggestions('blob', packs: _packs);
      expect(suggestions, [const CustomEmojiSuggestion(_blob, packName: 'x')]);
      expect((suggestions.single as CustomEmojiSuggestion).packName, 'My pack');
      expect(
        emojiSuggestions('sticker', packs: _packs),
        isEmpty,
        reason: 'stickers are no emoticons',
      );
      final cat = emojiSuggestions('cat', packs: _packs, limit: 100);
      expect(cat.first, isA<StandardEmojiSuggestion>());
      expect(cat.whereType<CustomEmojiSuggestion>().map((s) => s.shortcode), [
        'blobcat',
        'smilecat',
      ]);
    });

    test('search the Chinese names', () {
      expect(_emojiFor('拇指向上').first, '👍');
    });

    test('the standard shortcode of an emoji is its exact match', () {
      expect(EmojiShortcodeIndex.standardEmoji('thumbs_up')?.emoji, '👍');
      expect(EmojiShortcodeIndex.standardEmoji('Thumbs_Up')?.emoji, '👍');
      expect(EmojiShortcodeIndex.standardEmoji('thumbs'), isNull);
      expect(
        standardShortcodeOf('Japanese “here” button'),
        'japanese_here_button',
      );
    });
  });
}
