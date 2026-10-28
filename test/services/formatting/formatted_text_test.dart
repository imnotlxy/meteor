import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/formatting/formatted_text.dart';

FormattedText bold(String text, int start, int end) =>
    FormattedText(text, [FormatSpan(TextFormat.bold, start, end)]);

void main() {
  group('replaceRange', () {
    test('typing inside a span extends it', () {
      final result = bold('abcd', 1, 3).replaceRange(2, 0, 'X');
      expect(result.text, 'abXcd');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 1, 4)]);
    });

    test('typing at the end of a bold span continues it', () {
      final result = bold('ab cd', 0, 2).replaceRange(2, 0, 'X');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 3)]);
    });

    test('typing at the start of a span stays outside', () {
      final result = bold('ab cd', 3, 5).replaceRange(3, 0, 'X');
      expect(result.text, 'ab Xcd');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 4, 6)]);
    });

    test('typing after code or a link does not extend them', () {
      final text = FormattedText('ab cd', [
        const FormatSpan(TextFormat.code, 0, 2),
        const FormatSpan(TextFormat.link, 3, 5, url: 'https://a.example'),
      ]);
      final result = text.replaceRange(5, 0, '!').replaceRange(2, 0, '?');
      expect(result.text, 'ab? cd!');
      expect(result.spans, [
        const FormatSpan(TextFormat.code, 0, 2),
        const FormatSpan(TextFormat.link, 4, 6, url: 'https://a.example'),
      ]);
    });

    test('text before a span shifts it', () {
      final result = bold('ab cd', 3, 5).replaceRange(0, 0, '12');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 5, 7)]);
    });

    test('deleting inside a span shrinks it', () {
      final result = bold('abcdef', 1, 5).replaceRange(2, 2, '');
      expect(result.text, 'abef');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 1, 3)]);
    });

    test('deleting across a span edge clips it', () {
      final result = bold('abcdef', 2, 5).replaceRange(0, 3, '');
      expect(result.text, 'def');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 2)]);
    });

    test('deleting a whole span removes it', () {
      final result = bold('ab cd', 3, 5).replaceRange(2, 3, '');
      expect(result.text, 'ab');
      expect(result.spans, isEmpty);
    });

    test('replacing a fully formatted selection keeps the format', () {
      final result = bold('say word now', 4, 8).replaceRange(4, 4, 'thing');
      expect(result.text, 'say thing now');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 4, 9)]);
    });

    test('replacing text that starts before a span stays plain', () {
      final result = bold('abcdef', 2, 4).replaceRange(1, 2, 'XY');
      expect(result.text, 'aXYdef');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 3, 4)]);
    });

    test('pasting inside a span takes its formatting', () {
      final result = bold('abcd', 0, 4).replaceRange(2, 0, 'pasted\ntext');
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 15)]);
    });
  });

  group('applyTextChange', () {
    test('uses the caret to place an insertion among repeated characters', () {
      // Bold covers the first "a"; typing another "a" right after it must
      // land at offset 1 and continue the bold, not at offset 2.
      final result = bold('aa', 0, 1).applyTextChange('aaa', cursor: 2);
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 2)]);
    });

    test('backspace among repeated characters removes the right one', () {
      final result = bold('aaa', 0, 2).applyTextChange('aa', cursor: 1);
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 1)]);
    });

    test('IME composing updates at a span end stay inside the span', () {
      var text = bold('hi ', 0, 2);
      text = text.applyTextChange('hin ', cursor: 3);
      text = text.applyTextChange('hini ', cursor: 4);
      text = text.applyTextChange('hi你 ', cursor: 3);
      expect(text.text, 'hi你 ');
      expect(text.spans, [const FormatSpan(TextFormat.bold, 0, 3)]);
    });

    test('clearing the text drops every span', () {
      expect(bold('abc', 0, 3).applyTextChange('').spans, isEmpty);
    });
  });

  group('toggle', () {
    test('adds a format and merges with touching spans', () {
      final result = bold('abcdef', 0, 2).toggle(TextFormat.bold, 2, 4);
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 4)]);
    });

    test('removes a format when the whole selection has it', () {
      final result = bold('abcdef', 0, 6).toggle(TextFormat.bold, 2, 4);
      expect(result.spans, [
        const FormatSpan(TextFormat.bold, 0, 2),
        const FormatSpan(TextFormat.bold, 4, 6),
      ]);
    });

    test('partially formatted selections get formatted fully', () {
      final result = bold('abcdef', 0, 3).toggle(TextFormat.bold, 2, 6);
      expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 6)]);
    });

    test('whitespace gaps do not count as unformatted', () {
      final text = FormattedText('ab cd', [
        const FormatSpan(TextFormat.italic, 0, 2),
        const FormatSpan(TextFormat.italic, 3, 5),
      ]);
      expect(text.isFormatted(TextFormat.italic, 0, 5), isTrue);
      expect(text.toggle(TextFormat.italic, 0, 5).spans, isEmpty);
    });

    test('quote covers whole lines', () {
      final result = FormattedText('one\ntwo\nthree')
          .toggle(TextFormat.quote, 5, 6);
      expect(result.spans, [const FormatSpan(TextFormat.quote, 4, 7)]);
      expect(result.toggle(TextFormat.quote, 4, 5).spans, isEmpty);
    });

    test('setLink replaces existing links and null unlinks', () {
      final linked = FormattedText('a link here')
          .setLink(2, 6, 'https://one.example');
      final relinked = linked.setLink(2, 6, 'https://two.example');
      expect(relinked.spans, [
        const FormatSpan(TextFormat.link, 2, 6, url: 'https://two.example'),
      ]);
      expect(relinked.linkAt(3, 3), 'https://two.example');
      expect(relinked.setLink(2, 6, null).spans, isEmpty);
    });

    test('removeFormats clears only the selected range', () {
      final text = FormattedText('abcdef', [
        const FormatSpan(TextFormat.bold, 0, 6),
        const FormatSpan(TextFormat.italic, 1, 3),
      ]);
      expect(text.removeFormats(2, 4).spans, [
        const FormatSpan(TextFormat.bold, 0, 2),
        const FormatSpan(TextFormat.italic, 1, 2),
        const FormatSpan(TextFormat.bold, 4, 6),
      ]);
    });
  });

  test('trimmed shifts spans past leading whitespace', () {
    final result = bold('  hi there \n', 2, 4).trimmed();
    expect(result.text, 'hi there');
    expect(result.spans, [const FormatSpan(TextFormat.bold, 0, 2)]);
  });
}
