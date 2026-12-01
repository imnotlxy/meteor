import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';

import '../../support/message_documents.dart';

/// How long Markdown messages lay out: tables, the space beside quotes and
/// between blocks, the width of wrapped text and the underlines.
void main() {
  readHtmlWithoutDocuments();
  Future<void> pump(
    WidgetTester tester,
    String html, {
    double width = 360,
    Brightness brightness = Brightness.light,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        theme: ThemeData(brightness: brightness),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: width),
              child: Builder(
                builder: (context) => messageTextForTesting(
                  text: 'fallback',
                  formattedText: html,
                  style: Theme.of(context).textTheme.bodyMedium!,
                  linkColor: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Finder richText(String text) => find.text(text, findRichText: true);

  RenderParagraph paragraphOf(WidgetTester tester, String text) =>
      tester.renderObject<RenderParagraph>(richText(text));

  /// The glyph boxes of all of [text], in global coordinates.
  List<Rect> glyphRects(WidgetTester tester, String text) {
    final paragraph = paragraphOf(tester, text);
    final origin = paragraph.localToGlobal(Offset.zero);
    return [
      for (final box in paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.length),
      ))
        box.toRect().shift(origin),
    ];
  }

  group('Tables', () {
    testWidgets('align cells the way their column says', (tester) async {
      await pump(
        tester,
        '<table><thead><tr><th>Name</th><th align="center">Mid</th>'
        '<th align="right">Cost</th></tr></thead><tbody><tr><td>a</td>'
        '<td align="center">b</td><td align="right">c</td></tr></tbody>'
        '</table>',
      );

      for (final (start, middle, end) in [
        ('Name', 'Mid', 'Cost'),
        ('a', 'b', 'c'),
      ]) {
        final startCell = tester.getRect(richText(start));
        final middleCell = tester.getRect(richText(middle));
        final endCell = tester.getRect(richText(end));
        expect(
          glyphRects(tester, start).first.left,
          moreOrLessEquals(startCell.left, epsilon: 0.5),
        );
        expect(
          glyphRects(tester, middle).first.center.dx,
          moreOrLessEquals(middleCell.center.dx, epsilon: 0.5),
        );
        expect(
          glyphRects(tester, end).last.right,
          moreOrLessEquals(endCell.right, epsilon: 0.5),
        );
      }
    });

    testWidgets('scroll sideways when they do not fit a phone', (tester) async {
      await pump(
        tester,
        '<table><tr>${'<td>a long cell of text</td>' * 4}</tr></table>',
        width: 300,
        brightness: Brightness.dark,
      );

      final scrollable = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView),
      );
      expect(scrollable.scrollDirection, Axis.horizontal);
      expect(tester.getSize(find.byType(Table)).width, greaterThan(300));
      expect(tester.takeException(), isNull);
    });
  });

  group('Quotes', () {
    testWidgets('indent only the quoted text', (tester) async {
      await pump(
        tester,
        '<h2>Heading</h2><blockquote><p>quoted</p><p>— Someone</p>'
        '</blockquote><p>after</p>',
      );

      final textLeft = tester.getTopLeft(richText('Heading')).dx;
      expect(tester.getTopLeft(richText('after')).dx, textLeft);
      expect(
        tester.getTopLeft(richText('quoted\n\n— Someone')).dx,
        greaterThan(textLeft),
      );
    });

    testWidgets('alone keep the whole message one indented paragraph', (
      tester,
    ) async {
      await pump(tester, '<blockquote><p>only a quote</p></blockquote>');

      expect(find.byType(RichText), findsOneWidget);
    });
  });

  testWidgets('blocks are as far apart as the paragraphs of a text block', (
    tester,
  ) async {
    await pump(
      tester,
      '<p>one</p><p>two</p><blockquote><p>three</p></blockquote>'
      '<table><tr><td>four</td></tr></table>',
    );

    final paragraphs = tester.getRect(richText('one\n\ntwo'));
    final lineHeight = paragraphs.height / 3;
    final quote = tester.getRect(richText('three'));
    final table = tester.getRect(find.byType(Table));
    expect(quote.top - paragraphs.bottom, moreOrLessEquals(lineHeight));
    expect(table.top - quote.bottom, moreOrLessEquals(lineHeight));
  });

  testWidgets('wrapped text is only as wide as its longest line', (
    tester,
  ) async {
    const text = '一二三四五六七八九十一二三四五六七八九十一二三四五六七八九十';
    await pump(tester, '<b>$text</b>', width: 250);

    final lines = glyphRects(tester, text);
    final paragraph = tester.getRect(richText(text));
    final longestLine = lines
        .map((line) => line.right)
        .reduce((a, b) => a > b ? a : b);
    expect(lines.map((line) => line.top).toSet().length, greaterThan(1));
    expect(paragraph.width, lessThan(250));
    expect(paragraph.right, moreOrLessEquals(longestLine, epsilon: 0.5));
  });

  group('Underlines', () {
    List<Rect> underlines(WidgetTester tester, String text) {
      final painter = find
          .ancestor(of: richText(text), matching: find.byType(CustomPaint))
          .first;
      final rects = <Rect>[];
      expect(
        tester.renderObject(painter),
        paints..everything((method, arguments) {
          if (method == #drawRect) rects.add(arguments[0] as Rect);
          return true;
        }),
      );
      final origin = tester.getTopLeft(painter);
      return [for (final rect in rects) rect.shift(origin)];
    }

    /// The canvas calls painting [paragraph], with the painters around it
    /// [depth] levels up.
    List<Symbol> paintCalls(
      WidgetTester tester,
      Finder paragraph, {
      int depth = 0,
    }) {
      final painter = find
          .ancestor(of: paragraph, matching: find.byType(CustomPaint))
          .at(depth);
      final calls = <Symbol>[];
      expect(
        tester.renderObject(painter),
        paints..everything((method, arguments) {
          calls.add(method);
          return true;
        }),
      );
      return calls;
    }

    testWidgets('leave out text of another direction inside a link', (
      tester,
    ) async {
      // In a left-to-right line the Hebrew words show right to left, so the
      // link's Hebrew word sits left of the Hebrew word before the link.
      const text = 'abc \u05D0\u05D1\u05D2 \u05D3\u05D4\u05D5 xyz';
      await pump(
        tester,
        'abc \u05D0\u05D1\u05D2 '
        '<a href="https://x.example">\u05D3\u05D4\u05D5 xyz</a>',
      );

      final paragraph = paragraphOf(tester, text);
      final origin = paragraph.localToGlobal(Offset.zero);
      Rect extentOf(int start, int end) => paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: end),
          )
          .map((box) => box.toRect().shift(origin))
          .reduce((a, b) => a.expandToInclude(b));
      final outside = extentOf(4, 7);
      final linkHebrew = extentOf(8, 11);
      final linkLatin = extentOf(12, 15);
      final drawn = underlines(tester, text);

      expect(linkHebrew.right, lessThanOrEqualTo(outside.left + 0.01));
      expect(drawn, hasLength(2));
      for (final underline in drawn) {
        expect(
          underline.right <= outside.left + 0.01 ||
              underline.left >= outside.right - 0.01,
          isTrue,
          reason: '$underline runs under $outside',
        );
      }
      expect(
        drawn.any((underline) => underline.left <= linkHebrew.left + 0.01),
        isTrue,
      );
      expect(
        drawn.any((underline) => underline.right >= linkLatin.right - 0.01),
        isTrue,
      );
    });

    for (final (name, html, text) in [
      (
        'a link',
        '<a href="https://x.example"><span data-mx-bg-color="#ffff00">'
            'link</span></a>',
        'link',
      ),
      ('<u>', '<u><span data-mx-bg-color="#ffff00">under</span></u>', 'under'),
    ]) {
      testWidgets('of $name show over its text background', (tester) async {
        await pump(tester, html);

        final backgrounds = <Color?>[];
        tester.widget<RichText>(find.byType(RichText)).text.visitChildren((
          span,
        ) {
          backgrounds.add(span.style?.backgroundColor);
          return true;
        });
        expect(backgrounds, contains(const Color(0xffffff00)));
        final calls = paintCalls(tester, richText(text));
        expect(calls, contains(#drawParagraph));
        expect(calls, contains(#drawRect));
        expect(
          calls.lastIndexOf(#drawParagraph),
          lessThan(calls.indexOf(#drawRect)),
        );
        expect(underlines(tester, text), hasLength(1));
      });
    }

    testWidgets('show under the mask of a hidden spoiler', (tester) async {
      await pump(
        tester,
        '<a href="https://x.example">link</a> '
        '<span data-mx-spoiler>secret</span>',
      );

      final calls = paintCalls(tester, find.byType(RichText), depth: 1);
      expect(calls, contains(#drawRect));
      expect(calls, contains(#drawRRect));
      expect(
        calls.lastIndexOf(#drawRect),
        lessThan(calls.lastIndexOf(#drawRRect)),
      );
    });

    testWidgets('of a link wrapped over many lines are measured once', (
      tester,
    ) async {
      final text = List.filled(400, 'word').join(' ');
      await pump(tester, '<a href="https://x.example">$text</a>', width: 120);
      final lineTops = {
        for (final box in paragraphOf(tester, text).getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: text.length),
        ))
          box.top,
      };

      final drawn = underlines(tester, text);
      final measurements = underlineMeasurementsForTesting;
      final repainted = underlines(tester, text);

      expect(lineTops.length, greaterThan(100));
      expect(drawn, hasLength(lineTops.length));
      for (var index = 1; index < drawn.length; index++) {
        expect(drawn[index].top, greaterThan(drawn[index - 1].top));
        expect(drawn[index].height, drawn.first.height);
      }
      expect(repainted, drawn);
      expect(underlineMeasurementsForTesting, measurements);
    });

    testWidgets('are left to the painter, not to the fonts of the runs', (
      tester,
    ) async {
      await pump(
        tester,
        'a <a href="https://x.example">link <code>code</code> '
        '<b>bold</b></a> b',
      );

      final spans = <TextSpan>[];
      tester.widget<RichText>(find.byType(RichText)).text.visitChildren((span) {
        if (span is TextSpan) spans.add(span);
        return true;
      });
      expect(
        spans.where(
          (span) =>
              span.style?.decoration?.contains(TextDecoration.underline) ??
              false,
        ),
        isEmpty,
      );
      final drawn = underlines(tester, 'a link code bold b');
      expect(drawn, isNotEmpty);
      for (final underline in drawn) {
        expect(underline.top, drawn.first.top);
        expect(underline.height, drawn.first.height);
      }
      for (var index = 1; index < drawn.length; index++) {
        expect(
          drawn[index].left,
          moreOrLessEquals(drawn[index - 1].right, epsilon: 0.01),
        );
      }
    });

    testWidgets('sit as far below the text on every line, equally thick', (
      tester,
    ) async {
      const words = 'link words that wrap over more than one line here';
      await pump(tester, '<a href="https://x.example">$words</a>', width: 200);

      final paragraph = paragraphOf(tester, words);
      final origin = paragraph.localToGlobal(Offset.zero);
      final glyphs = [
        for (final box in paragraph.getBoxesForSelection(
          const TextSelection(baseOffset: 0, extentOffset: words.length),
          boxHeightStyle: ui.BoxHeightStyle.tight,
        ))
          box.toRect().shift(origin),
      ];
      final lines = <double, Rect>{};
      for (final glyph in glyphs) {
        lines.update(
          glyph.bottom,
          (line) => line.expandToInclude(glyph),
          ifAbsent: () => glyph,
        );
      }
      final drawn = underlines(tester, words);
      final devicePixelRatio = tester.view.devicePixelRatio;

      expect(lines.length, greaterThan(1));
      expect(drawn, hasLength(lines.length));
      final gaps = <double>{};
      for (final (index, line) in lines.values.indexed) {
        final underline = drawn[index];
        expect(underline.left, moreOrLessEquals(line.left));
        expect(underline.right, moreOrLessEquals(line.right));
        expect(underline.height, drawn.first.height);
        expect(underline.top, greaterThan(line.center.dy));
        expect(underline.bottom, lessThan(line.bottom + underline.height));
        final devicePixels = underline.height * devicePixelRatio;
        expect(devicePixels, moreOrLessEquals(devicePixels.roundToDouble()));
        gaps.add(((underline.top - line.bottom) * 1000).round() / 1000);
      }
      expect(gaps, hasLength(1));
    });
  });
}
