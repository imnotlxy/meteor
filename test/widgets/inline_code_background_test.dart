import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/inline_code_background.dart';

import '../support/message_documents.dart';

/// System fonts whose differing ascents and descents made the seams; the
/// pixel checks are skipped where they are not installed.
const _fontFiles = {
  'SeamMono': '/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf',
  'SeamCjk': '/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc',
};

String? _emojiFontFile() {
  final home = Platform.environment['HOME'];
  for (final path in [
    '/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf',
    if (home != null) '$home/.local/share/fonts/NotoColorEmoji.ttf',
  ]) {
    if (File(path).existsSync()) return path;
  }
  return null;
}

final _missingFonts =
    _emojiFontFile() == null ||
    _fontFiles.values.any((path) => !File(path).existsSync());

const _fonts = AppFonts(
  emoji: 'SeamEmoji',
  monospace: 'SeamMono',
  monospaceFallback: ['SeamCjk'],
);

const _white = Color(0xFFFFFFFF);
const _black = Color(0xFF000000);

Future<void> _loadFonts() async {
  final families = {..._fontFiles, 'SeamEmoji': _emojiFontFile()!};
  for (final MapEntry(key: family, value: path) in families.entries) {
    final bytes = File(path).readAsBytesSync();
    await (FontLoader(
      family,
    )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
  }
}

Widget _app(Widget child, {double width = 600}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    localizationsDelegates: appLocalizationsDelegates,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF1976D2))
          .copyWith(surface: _white, surfaceContainerHighest: _black),
      extensions: const [_fonts],
    ),
    home: Material(
      color: _white,
      child: Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(
          key: _boundaryKey,
          child: ColoredBox(
            color: _white,
            child: Padding(
              padding: const EdgeInsets.all(8),
              child: SizedBox(width: width, child: child),
            ),
          ),
        ),
      ),
    ),
  );
}

final _boundaryKey = GlobalKey();

class _Pixels {
  final int width;
  final int height;
  final ByteData data;

  _Pixels(this.width, this.height, this.data);

  bool isBlank(int x, int y) {
    final offset = (y * width + x) * 4;
    return data.getUint8(offset) == 0xFF &&
        data.getUint8(offset + 1) == 0xFF &&
        data.getUint8(offset + 2) == 0xFF;
  }
}

Future<_Pixels> _capture(WidgetTester tester) async {
  final boundary =
      tester.renderObject(find.byKey(_boundaryKey)) as RenderRepaintBoundary;
  return (await tester.runAsync(() async {
    final image = await boundary.toImage();
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final pixels = _Pixels(image.width, image.height, data!);
    image.dispose();
    return pixels;
  }))!;
}

/// Checks that the background of each line in [lines], global rects of the
/// code's text boxes, has one top and one bottom edge with nothing blank in
/// between, which a seam would break.
void _expectSeamless(_Pixels pixels, List<Rect> lines, Offset origin) {
  expect(lines, isNotEmpty);
  for (final line in lines) {
    final rect = line.shift(-origin);
    // The rounded corners are left out.
    final left = rect.left.ceil() + 4;
    final right = rect.right.floor() - 4;
    final searchTop = rect.top.floor().clamp(0, pixels.height - 1);
    final searchBottom = (rect.bottom.ceil() - 1).clamp(0, pixels.height - 1);
    final tops = <int>{};
    final bottoms = <int>{};
    for (var x = left; x < right; x++) {
      var top = -1;
      var bottom = -1;
      for (var y = searchTop; y <= searchBottom; y++) {
        if (!pixels.isBlank(x, y)) {
          if (top < 0) top = y;
          bottom = y;
        }
      }
      expect(top, isNot(-1), reason: 'column $x of $line has no background');
      for (var y = top; y <= bottom; y++) {
        expect(
          pixels.isBlank(x, y),
          isFalse,
          reason: 'gap at ($x, $y) in $line',
        );
      }
      tops.add(top);
      bottoms.add(bottom);
    }
    expect(tops, hasLength(1), reason: 'top edges of $line: $tops');
    expect(bottoms, hasLength(1), reason: 'bottom edges of $line: $bottoms');
  }
}

RenderParagraph _codeParagraph(WidgetTester tester) {
  return tester
      .renderObjectList<RenderParagraph>(find.byType(RichText))
      .firstWhere((paragraph) => paragraph.text.toPlainText().contains('ab'));
}

List<Rect> _globalLines(RenderBox box, Iterable<TextBox> boxes) {
  final origin = box.localToGlobal(Offset.zero);
  return [
    for (final line in InlineCodeBackground.lineRects(boxes))
      line.shift(origin),
  ];
}

/// The rounded rects [renderObject] and its children paint in [color].
List<RRect> _paintedRRects(RenderObject renderObject, Color color) {
  final rrects = <RRect>[];
  expect(
    renderObject,
    paints..everything((method, arguments) {
      if (method == #drawRRect &&
          (arguments[1] as Paint).color.toARGB32() == color.toARGB32()) {
        rrects.add(arguments[0] as RRect);
      }
      return true;
    }),
  );
  return rrects;
}

void _expectRadius(RRect rrect, Radius radius) {
  expect([
    rrect.tlRadius,
    rrect.trRadius,
    rrect.blRadius,
    rrect.brRadius,
  ], everyElement(radius));
}

/// Checks that [rrects] are the rounded backgrounds of [lines], each wider
/// than its text by the padding on both sides.
void _expectRoundedLines(List<RRect> rrects, List<Rect> lines) {
  expect(rrects, hasLength(lines.length));
  for (final (index, rrect) in rrects.indexed) {
    _expectRadius(rrect, InlineCodeBackground.radius);
    expect(
      rrect.outerRect,
      rectMoreOrLessEquals(
        Rect.fromLTRB(
          lines[index].left - InlineCodeBackground.horizontalPadding,
          lines[index].top,
          lines[index].right + InlineCodeBackground.horizontalPadding,
          lines[index].bottom,
        ),
      ),
    );
  }
}

const _wrappingCode = 'abcdef ghijkl mnopqr stuvwx';

const _cases = {
  'Latin and CJK': 'ab中文cd',
  'Latin and emoji': 'ab😀cd',
  'CJK and emoji wrapping': 'ab中文😀cd中文😀ef中文😀gh中文😀ij中文😀kl',
};

void main() {
  readHtmlWithoutDocuments();
  group('lineRects', () {
    test('merges the boxes of a line into one rect', () {
      final lines = InlineCodeBackground.lineRects([
        const TextBox.fromLTRBD(0, 2, 10, 14, TextDirection.ltr),
        const TextBox.fromLTRBD(10, 0, 20, 16, TextDirection.ltr),
        const TextBox.fromLTRBD(20, 3, 30, 13, TextDirection.ltr),
      ]);

      expect(lines, [const Rect.fromLTRB(0, 0, 30, 16)]);
    });

    test('keeps a rect per wrapped line', () {
      final lines = InlineCodeBackground.lineRects([
        const TextBox.fromLTRBD(40, 0, 60, 16, TextDirection.ltr),
        const TextBox.fromLTRBD(0, 20, 12, 34, TextDirection.ltr),
        const TextBox.fromLTRBD(12, 18, 30, 36, TextDirection.ltr),
      ]);

      expect(lines, [
        const Rect.fromLTRB(40, 0, 60, 16),
        const Rect.fromLTRB(0, 18, 30, 36),
      ]);
    });
  });

  group('lineRectsOf', () {
    List<TextBox> boxesFor(TextSelection selection) =>
        switch ((selection.start, selection.end)) {
          (0, 5) => const [
            TextBox.fromLTRBD(0, 0, 30, 10, TextDirection.ltr),
            TextBox.fromLTRBD(0, 12, 20, 22, TextDirection.ltr),
          ],
          (2, 3) => const [TextBox.fromLTRBD(20, 0, 30, 10, TextDirection.ltr)],
          _ => throw StateError('unexpected $selection'),
        };

    TextPosition positionAt(Offset offset) =>
        TextPosition(offset: offset.dy > 11 ? 3 : 0);

    test('leaves out the space the code wraps at', () {
      final lines = InlineCodeBackground.lineRectsOf(
        text: 'ab cd',
        range: const TextRange(start: 0, end: 5),
        boxesFor: boxesFor,
        positionAt: positionAt,
      );

      expect(lines, [
        const Rect.fromLTRB(0, 0, 20, 10),
        const Rect.fromLTRB(0, 12, 20, 22),
      ]);
    });

    test('keeps a wrap without space whole', () {
      final lines = InlineCodeBackground.lineRectsOf(
        text: 'abxcd',
        range: const TextRange(start: 0, end: 5),
        boxesFor: boxesFor,
        positionAt: positionAt,
      );

      expect(lines, [
        const Rect.fromLTRB(0, 0, 30, 10),
        const Rect.fromLTRB(0, 12, 20, 22),
      ]);
    });
  });

  group('message inline code background', () {
    setUpAll(() async {
      if (!_missingFonts) await _loadFonts();
    });

    for (final MapEntry(key: name, value: code) in _cases.entries) {
      testWidgets('has no seams: $name', skip: _missingFonts, (tester) async {
        tester.view
          ..physicalSize = const Size(800, 400)
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _app(
            messageTextForTesting(
              text: code,
              formattedText: 'x <code>$code</code> y',
              style: const TextStyle(fontSize: 16, color: _black),
            ),
            width: code.length > 10 ? 120 : 600,
          ),
        );

        final paragraph = _codeParagraph(tester);
        final text = paragraph.text.toPlainText();
        final start = text.indexOf('ab');
        final lines = _globalLines(
          paragraph,
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: start, extentOffset: start + code.length),
          ),
        );
        if (code.length > 10) expect(lines.length, greaterThan(1));
        final origin = tester
            .renderObject<RenderBox>(find.byKey(_boundaryKey))
            .localToGlobal(Offset.zero);
        _expectSeamless(await _capture(tester), lines, origin);
      });
    }

    testWidgets('rounds every line of code that wraps', (tester) async {
      const style = TextStyle(fontSize: 16, color: _black);
      await tester.pumpWidget(
        _app(
          messageTextForTesting(
            text: 'unused',
            formattedText: 'x <code>$_wrappingCode</code> y',
            style: style,
          ),
          width: 120,
        ),
      );

      final paragraph = _codeParagraph(tester);
      final start = paragraph.text.toPlainText().indexOf('ab');
      final decoration = tester.renderObject<RenderBox>(
        find
            .ancestor(
              of: find.byType(RichText).first,
              matching: find.byType(CustomPaint),
            )
            .first,
      );
      final lines =
          InlineCodeBackground.lineRectsOf(
                text: paragraph.text.toPlainText(),
                range: TextRange(
                  start: start,
                  end: start + _wrappingCode.length,
                ),
                boxesFor: paragraph.getBoxesForSelection,
                positionAt: paragraph.getPositionForOffset,
              )
              .map(
                (line) => line.shift(
                  paragraph.localToGlobal(Offset.zero, ancestor: decoration),
                ),
              )
              .toList();
      expect(lines.length, greaterThan(1));

      _expectRoundedLines(
        _paintedRRects(decoration, _black.withValues(alpha: 0.15)),
        lines,
      );
      // Visibly round at the size of chat text, yet not the pill of a mention.
      final lineHeight = lines.first.height;
      expect(InlineCodeBackground.radius.x, greaterThan(lineHeight * 0.3));
      expect(InlineCodeBackground.radius.x, lessThan(lineHeight * 0.5));
    });

    testWidgets('rounds a code block more than inline code', (tester) async {
      await tester.pumpWidget(
        _app(
          messageTextForTesting(
            text: 'unused',
            formattedText: '<pre><code>ab cd</code></pre>',
            style: const TextStyle(fontSize: 16, color: _black),
          ),
        ),
      );

      final paragraph = _codeParagraph(tester);
      final decoration = tester.renderObject<RenderBox>(
        find
            .ancestor(
              of: find.byType(RichText).first,
              matching: find.byType(CustomPaint),
            )
            .first,
      );
      final block = _paintedRRects(
        decoration,
        _black.withValues(alpha: 0.15),
      ).single;
      final text = paragraph
          .getBoxesForSelection(
            const TextSelection(baseOffset: 0, extentOffset: 5),
          )
          .single
          .toRect()
          .shift(paragraph.localToGlobal(Offset.zero, ancestor: decoration));

      _expectRadius(block, block.tlRadius);
      expect(block.tlRadiusX, greaterThan(InlineCodeBackground.radius.x));
      // A block of one line keeps straight sides between its corners, and
      // its text stays clear of them.
      expect(block.height, greaterThan(block.tlRadiusY * 2));
      expect(text.left - block.left, greaterThanOrEqualTo(8));
      expect(block.right - text.right, greaterThanOrEqualTo(8));
      expect(text.top - block.top, greaterThanOrEqualTo(6));
      expect(block.bottom - text.bottom, greaterThanOrEqualTo(6));
    });

    testWidgets('rounds code in a superscript at its smaller size', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          messageTextForTesting(
            text: 'unused',
            formattedText: 'x<sup>n <code>ab</code></sup>',
            style: const TextStyle(fontSize: 16, color: _black),
          ),
        ),
      );

      final backdrop = tester.renderObject<RenderBox>(
        find.byType(InlineCodeParagraphBackdrop),
      );
      final script = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.byType(InlineCodeParagraphBackdrop),
          matching: find.byType(RichText),
        ),
      );
      final code = script
          .getBoxesForSelection(
            const TextSelection(baseOffset: 2, extentOffset: 4),
          )
          .single
          .toRect()
          .shift(script.localToGlobal(Offset.zero, ancestor: backdrop));
      const scale = 0.75;

      final background = _paintedRRects(
        backdrop,
        _black.withValues(alpha: 0.15),
      ).single;
      _expectRadius(background, InlineCodeBackground.radius * scale);
      expect(
        background.outerRect,
        rectMoreOrLessEquals(
          Rect.fromLTRB(
            code.left - InlineCodeBackground.horizontalPadding * scale,
            code.top,
            code.right + InlineCodeBackground.horizontalPadding * scale,
            code.bottom,
          ),
        ),
      );
      script.text.visitChildren((span) {
        expect(span.style?.backgroundColor, isNull);
        return true;
      });
    });

    testWidgets(
      'select all copies the code as text',
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
      (tester) async {
        final copied = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied.add((call.arguments as Map)['text'] as String);
            }
            return null;
          },
        );
        addTearDown(
          () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          ),
        );
        await tester.pumpWidget(
          _app(
            messageTextForTesting(
              text: 'unused',
              formattedText: 'run <code>ab中文😀cd</code> now',
              style: const TextStyle(fontSize: 16, color: _black),
              selectable: true,
            ),
          ),
        );

        await tester.tapAt(tester.getCenter(find.byType(RichText).first));
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();

        expect(copied, ['run ab中文😀cd now']);
      },
    );
  });

  group('composer inline code background', () {
    setUpAll(() async {
      if (!_missingFonts) await _loadFonts();
    });

    Future<RenderEditable> pumpComposer(
      WidgetTester tester,
      String code, {
      double width = 600,
      String before = 'x ',
      int? maxLines,
    }) async {
      tester.view
        ..physicalSize = const Size(800, 400)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final text = '$before$code y';
      final controller = FormattingTextEditingController()
        ..formattedText = FormattedText(text, [
          FormatSpan(
            TextFormat.code,
            before.length,
            before.length + code.length,
          ),
        ]);
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _app(
          FormattingCodeBackdrop(
            controller: controller,
            child: TextField(
              controller: controller,
              maxLines: maxLines,
              showCursor: false,
              decoration: const InputDecoration(
                border: InputBorder.none,
                isCollapsed: true,
              ),
              // The composer's line height, which keeps CJK glyphs inside
              // their line.
              style: const TextStyle(fontSize: 16, height: 1.3, color: _black),
            ),
          ),
          width: width,
        ),
      );
      return tester.renderObject<RenderEditable>(
        find.descendant(
          of: find.byType(EditableText),
          matching: find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_Editable',
          ),
        ),
      );
    }

    for (final MapEntry(key: name, value: code) in _cases.entries) {
      testWidgets('has no seams: $name', skip: _missingFonts, (tester) async {
        final editable = await pumpComposer(
          tester,
          code,
          width: code.length > 10 ? 120 : 600,
        );

        final lines = _globalLines(
          editable,
          editable.getBoxesForSelection(
            TextSelection(baseOffset: 2, extentOffset: 2 + code.length),
          ),
        );
        if (code.length > 10) expect(lines.length, greaterThan(1));
        final origin = tester
            .renderObject<RenderBox>(find.byKey(_boundaryKey))
            .localToGlobal(Offset.zero);
        _expectSeamless(await _capture(tester), lines, origin);
      });
    }

    testWidgets('rounds every line of code that wraps', (tester) async {
      final editable = await pumpComposer(tester, _wrappingCode, width: 120);

      final backdrop = tester.renderObject<RenderBox>(
        find.descendant(
          of: find.byType(InlineCodeBackdrop),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget.runtimeType.toString() == '_InlineCodeBackdropPaint',
          ),
        ),
      );
      // The backdrop paints in the coordinates of the editable.
      final lines = InlineCodeBackground.lineRectsOf(
        text: editable.plainText,
        range: const TextRange(start: 2, end: 2 + _wrappingCode.length),
        boxesFor: editable.getBoxesForSelection,
        positionAt: (offset) =>
            editable.getPositionForPoint(editable.localToGlobal(offset)),
      );
      expect(lines.length, greaterThan(1));

      _expectRoundedLines(_paintedRRects(backdrop, _black), lines);
    });

    testWidgets('follows the field as it scrolls', skip: _missingFonts, (
      tester,
    ) async {
      const before = 'one\ntwo\nthree\n';
      final editable = await pumpComposer(
        tester,
        'ab中文cd',
        before: before,
        maxLines: 2,
      );
      final scrollable = tester.state<ScrollableState>(
        find.descendant(
          of: find.byType(EditableText),
          matching: find.byType(Scrollable),
        ),
      );
      scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pump();

      final lines = _globalLines(
        editable,
        editable.getBoxesForSelection(
          const TextSelection(
            baseOffset: before.length,
            extentOffset: before.length + 6,
          ),
        ),
      );
      final origin = tester
          .renderObject<RenderBox>(find.byKey(_boundaryKey))
          .localToGlobal(Offset.zero);
      _expectSeamless(await _capture(tester), lines, origin);
    });

    testWidgets('code spans carry no background of their own', (tester) async {
      await pumpComposer(tester, 'ab中文cd');

      final span = tester
          .widget<EditableText>(find.byType(EditableText))
          .controller
          .buildTextSpan(
            context: tester.element(find.byType(EditableText)),
            withComposing: false,
          );
      final backgrounds = <Color?>[];
      span.visitChildren((child) {
        if (child is TextSpan && (child.text?.contains('ab') ?? false)) {
          backgrounds.add(child.style?.backgroundColor);
        }
        return true;
      });
      expect(backgrounds, [null]);
    });
  });
}
