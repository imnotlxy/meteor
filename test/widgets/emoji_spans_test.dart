import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

const _emoji = 'Test Emoji';

List<(String, String?)> _leaves(InlineSpan span) {
  final leaves = <(String, String?)>[];
  span.visitChildren((child) {
    if (child is TextSpan && child.text != null) {
      leaves.add((child.text!, child.style?.fontFamily));
    }
    return true;
  });
  return leaves;
}

void main() {
  group('withEmojiFont', () {
    test('returns the same span when nothing needs the emoji font', () {
      const span = TextSpan(
        text: 'Hello 你好 \u{1F600}',
        children: [TextSpan(text: '©')],
      );
      expect(identical(withEmojiFont(span, _emoji), span), isTrue);
    });

    test('splits emoji runs into spans with the emoji font', () {
      final span = withEmojiFont(
        const TextSpan(text: 'I ❤️☺️ you ✌\u{1F3FD}'),
        _emoji,
      );
      expect(_leaves(span), [
        ('I ', null),
        ('❤️☺️', _emoji),
        (' you ', null),
        ('✌\u{1F3FD}', _emoji),
      ]);
      expect(span.toPlainText(), 'I ❤️☺️ you ✌\u{1F3FD}');
    });

    test('keeps style and recognizer on split nested spans', () {
      final recognizer = TapGestureRecognizer();
      addTearDown(recognizer.dispose);
      const bold = TextStyle(fontWeight: FontWeight.w700);
      final span = withEmojiFont(
        TextSpan(
          children: [
            const TextSpan(text: 'plain '),
            TextSpan(text: 'link❤️', style: bold, recognizer: recognizer),
          ],
        ),
        _emoji,
      );
      final nested = (span as TextSpan).children![1] as TextSpan;
      expect(nested.style, bold);
      final pieces = nested.children!.cast<TextSpan>();
      expect(pieces.map((piece) => piece.text), ['link', '❤️']);
      expect(pieces.map((piece) => piece.recognizer), [recognizer, recognizer]);
      expect(pieces.last.style?.fontFamily, _emoji);
    });

    test('finds an emoji split across formatting spans', () {
      const bold = TextStyle(fontWeight: FontWeight.w700);
      final span = withEmojiFont(
        const TextSpan(
          children: [
            TextSpan(text: 'I ❤', style: bold),
            TextSpan(text: '\uFE0F you'),
          ],
        ),
        _emoji,
      );
      expect(_leaves(span), [
        ('I ', null),
        ('❤', _emoji),
        ('\uFE0F', _emoji),
        (' you', null),
      ]);
      final boldPart = (span as TextSpan).children!.first as TextSpan;
      expect(boldPart.style, bold);
      expect(span.toPlainText(), 'I ❤\uFE0F you');
    });

    test('finds an emoji split between a span and its children', () {
      final span = withEmojiFont(
        const TextSpan(
          text: 'a✌',
          children: [
            TextSpan(text: '\u{1F3FD}b'),
            TextSpan(text: 'c'),
          ],
        ),
        _emoji,
      );
      expect(_leaves(span), [
        ('a', null),
        ('✌', _emoji),
        ('\u{1F3FD}', _emoji),
        ('b', null),
        ('c', null),
      ]);
    });

    test('counts placeholders when mapping emoji back to spans', () {
      final span = withEmojiFont(
        const TextSpan(
          children: [
            WidgetSpan(child: SizedBox()),
            TextSpan(text: 'x❤\uFE0F'),
          ],
        ),
        _emoji,
      );
      expect(_leaves(span), [('x', null), ('❤\uFE0F', _emoji)]);
    });

    test('leaves spans with a semantics label alone', () {
      const span = TextSpan(text: '❤️', semanticsLabel: 'Spoiler');
      expect(identical(withEmojiFont(span, _emoji), span), isTrue);
    });
  });

  testWidgets('composer finds an emoji split by bold formatting', (
    tester,
  ) async {
    const text = 'a❤\uFE0Fb';
    final controller = FormattingTextEditingController(text: text);
    addTearDown(controller.dispose);
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 2);
    controller.toggleFormat(TextFormat.bold);
    controller.selection = const TextSelection.collapsed(offset: 4);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          colorScheme: const ColorScheme.light(),
          fonts: const AppFonts(emoji: _emoji, monospace: 'Mono'),
        ),
        home: Scaffold(
          body: TextField(controller: controller, autofocus: true),
        ),
      ),
    );
    await tester.pump();

    final editable = tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable;
    expect(editable.text!.toPlainText(), text);
    expect(_leaves(editable.text!).where((leaf) => leaf.$2 == _emoji), [
      ('❤', _emoji),
      ('\uFE0F', _emoji),
    ]);
  });

  testWidgets('composer finds an emoji split by the composing region', (
    tester,
  ) async {
    const text = 'a❤\uFE0Fb';
    final controller = FormattingTextEditingController(text: text);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          colorScheme: const ColorScheme.light(),
          fonts: const AppFonts(emoji: _emoji, monospace: 'Mono'),
        ),
        home: Scaffold(
          body: TextField(controller: controller, autofocus: true),
        ),
      ),
    );
    controller.value = controller.value.copyWith(
      selection: const TextSelection.collapsed(offset: 2),
      composing: const TextRange(start: 0, end: 2),
    );
    await tester.pump();

    final editable = tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable;
    expect(editable.text!.toPlainText(), text);
    expect(_leaves(editable.text!).where((leaf) => leaf.$2 == _emoji), [
      ('❤', _emoji),
      ('\uFE0F', _emoji),
    ]);
  });

  testWidgets('EmojiText uses the theme emoji font', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          colorScheme: const ColorScheme.light(),
          fonts: const AppFonts(emoji: _emoji, monospace: 'Mono'),
        ),
        home: const EmojiText('👍❤️'),
      ),
    );
    final paragraph = tester.renderObject<RenderParagraph>(
      find.byType(RichText),
    );
    expect(_leaves(paragraph.text), [('👍❤️', _emoji)]);
  });

  testWidgets('composer carets and selections follow the original text', (
    tester,
  ) async {
    const text = 'a❤️b☺️c';
    final controller = FormattingTextEditingController(text: text);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(
          colorScheme: const ColorScheme.light(),
          fonts: const AppFonts(emoji: _emoji, monospace: 'Mono'),
        ),
        home: Scaffold(
          body: TextField(controller: controller, autofocus: true),
        ),
      ),
    );
    await tester.pump();

    final editable = tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable;
    expect(editable.text!.toPlainText(), text);
    expect(_leaves(editable.text!).where((leaf) => leaf.$2 == _emoji), [
      ('❤️', _emoji),
      ('☺️', _emoji),
    ]);

    final boundaries = [0, 1, 3, 4, 6, 7];
    final carets = [
      for (final offset in boundaries)
        editable.getLocalRectForCaret(TextPosition(offset: offset)).left,
    ];
    for (var i = 1; i < carets.length; i++) {
      expect(carets[i], greaterThan(carets[i - 1]));
    }
    for (final offset in boundaries) {
      final caret = editable.getLocalRectForCaret(TextPosition(offset: offset));
      final position = editable.getPositionForPoint(
        editable.localToGlobal(caret.centerLeft + const Offset(0.5, 0)),
      );
      expect(position.offset, offset);
    }

    controller.selection = const TextSelection(baseOffset: 1, extentOffset: 3);
    await tester.pump();
    expect(controller.selection.textInside(text), '❤️');
    final boxes = editable.getBoxesForSelection(controller.selection);
    expect(boxes, isNotEmpty);
    expect(boxes.first.left, moreOrLessEquals(carets[1], epsilon: 0.5));
    expect(boxes.last.right, moreOrLessEquals(carets[2], epsilon: 0.5));
  });
}
