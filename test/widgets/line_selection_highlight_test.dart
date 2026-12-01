import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/line_selection_highlight.dart';

import '../support/app_harness.dart';

/// Two of the test fonts at two sizes stand in for a Latin font and the CJK
/// font it falls back to: runs whose glyphs differ in height on one line.
const _base = TextStyle(fontFamily: 'FlutterTest', fontSize: 16, height: 1.3);
const _other = TextStyle(fontFamily: 'Ahem', fontSize: 11);

const _mixed = TextSpan(
  style: _base,
  children: [
    TextSpan(text: 'uptime '),
    TextSpan(text: 'XXXXXX', style: _other),
    TextSpan(text: ' kernel '),
    TextSpan(text: 'XXXX', style: _other),
    TextSpan(text: ' restart '),
    TextSpan(text: 'XXXXXXXX', style: _other),
    TextSpan(text: ' window'),
  ],
);

const _selectionColor = Color(0x47123456);

Widget _app(Widget child) => testApp(
  theme: ThemeData(
    textSelectionTheme: const TextSelectionThemeData(
      selectionColor: _selectionColor,
    ),
  ),
  home: Scaffold(
    body: Align(
      alignment: Alignment.topLeft,
      child: SizedBox(width: 200, child: child),
    ),
  ),
);

Future<void> _dragAcross(WidgetTester tester, Finder finder) async {
  final rect = tester.getRect(finder);
  final gesture = await tester.startGesture(
    rect.topLeft + const Offset(1, 2),
    kind: ui.PointerDeviceKind.mouse,
  );
  await tester.pump();
  await gesture.moveTo(rect.center);
  await tester.pump();
  await gesture.moveTo(rect.bottomRight - const Offset(1, 2));
  await tester.pump();
  await gesture.up();
  await tester.pump();
}

RenderLineSelectionHighlight _highlight(WidgetTester tester) =>
    tester.renderObject<RenderLineSelectionHighlight>(
      find
          .descendant(
            of: find.byType(LineSelectionHighlight),
            matching: find.byWidgetPredicate(
              (widget) => widget is SingleChildRenderObjectWidget,
            ),
          )
          .first,
    );

int _lineCount(RenderParagraph paragraph) => {
  for (final box in paragraph.getBoxesForSelection(
    TextSelection(
      baseOffset: 0,
      extentOffset: paragraph.text.toPlainText().length,
    ),
    boxHeightStyle: ui.BoxHeightStyle.max,
  ))
    box.bottom,
}.length;

/// Whether every two of [boxes] are either equally high and placed, or on
/// different lines.
bool _evenWithinLines(List<TextBox> boxes) {
  for (final a in boxes) {
    for (final b in boxes) {
      final sameLine = a.top < b.bottom && b.top < a.bottom;
      if (sameLine && (a.top != b.top || a.bottom != b.bottom)) {
        return false;
      }
    }
  }
  return true;
}

void main() {
  group('a selection in a selection area', () {
    Future<RenderParagraph> pumpSelected(WidgetTester tester) async {
      await tester.pumpWidget(
        _app(
          const SelectionArea(
            child: LineSelectionHighlight(child: Text.rich(_mixed)),
          ),
        ),
      );
      await _dragAcross(tester, find.byType(RichText));
      return tester.renderObject<RenderParagraph>(find.byType(RichText));
    }

    testWidgets('is as high as the line in every script of the line', (
      tester,
    ) async {
      final paragraph = await pumpSelected(tester);
      final selection = paragraph.selections.single;
      expect(selection.start, 0);
      expect(selection.end, paragraph.text.toPlainText().length);
      expect(
        _evenWithinLines(paragraph.getBoxesForSelection(selection)),
        isFalse,
        reason: 'the fonts of this test must differ in height',
      );

      final rects = selectedLineRects(paragraph);

      expect(_lineCount(paragraph), greaterThan(2));
      expect(rects, hasLength(_lineCount(paragraph)));
    });

    testWidgets('leaves no gap between lines and overlaps none', (
      tester,
    ) async {
      final paragraph = await pumpSelected(tester);
      final lineHigh = paragraph.getBoxesForSelection(
        paragraph.selections.single,
        boxHeightStyle: ui.BoxHeightStyle.max,
      );
      expect(
        lineHigh.first.top,
        isNot(0),
        reason: 'the line height of this test must not be whole pixels',
      );

      final rects = selectedLineRects(paragraph);

      expect(rects.first.top, 0);
      expect(rects.last.bottom, paragraph.size.height);
      for (var line = 1; line < rects.length; line++) {
        expect(rects[line].top, rects[line - 1].bottom);
      }
    });

    testWidgets('is painted once, in the selection color', (tester) async {
      final paragraph = await pumpSelected(tester);
      final highlight = _highlight(tester);

      expect(highlight.paragraph, same(paragraph));
      expect(paragraph.selectionColor!.a, 0);
      expect(highlight, paints..path(color: _selectionColor));
    });

    testWidgets('paints nothing while nothing is selected', (tester) async {
      await tester.pumpWidget(
        _app(
          const SelectionArea(
            child: LineSelectionHighlight(child: Text.rich(_mixed)),
          ),
        ),
      );
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byType(RichText),
      );

      expect(selectedLineRects(paragraph), isEmpty);
      expect(_highlight(tester), isNot(paints..path()));
    });

    testWidgets('skips a line with nothing selected between two parts', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          const SelectionArea(
            child: LineSelectionHighlight(
              child: Text.rich(
                TextSpan(
                  style: _base,
                  children: [
                    TextSpan(text: 'above\n'),
                    WidgetSpan(child: SizedBox(width: 30, height: 30)),
                    TextSpan(text: '\nbelow'),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await _dragAcross(tester, find.byType(RichText));
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byType(RichText),
      );

      final rects = selectedLineRects(paragraph);

      expect(rects, hasLength(2));
      expect(rects.first.top, 0);
      expect(rects.last.top, greaterThanOrEqualTo(rects.first.bottom + 30));
      expect(rects.last.bottom, paragraph.size.height);
    });
  });

  group('a selection in a text field', () {
    testWidgets('is as high as the line in every script of the line', (
      tester,
    ) async {
      final controller = _MixedController();
      addTearDown(controller.dispose);
      await tester.pumpWidget(
        _app(TextField(controller: controller, maxLines: null, style: _base)),
      );
      final editable = tester
          .state<EditableTextState>(find.byType(EditableText))
          .renderEditable;
      final everything = TextSelection(
        baseOffset: 0,
        extentOffset: controller.text.length,
      );

      expect(
        _evenWithinLines(_tightBoxes(editable, everything)),
        isFalse,
        reason: 'the fonts of this test must differ in height',
      );
      expect(
        _evenWithinLines(editable.getBoxesForSelection(everything)),
        isTrue,
      );
    });

    testWidgets('is so in text that is only selectable', (tester) async {
      await tester.pumpWidget(_app(const SelectableText.rich(_mixed)));
      final editable = tester
          .state<EditableTextState>(find.byType(EditableText))
          .renderEditable;
      final everything = TextSelection(
        baseOffset: 0,
        extentOffset: _mixed.toPlainText().length,
      );

      expect(
        _evenWithinLines(editable.getBoxesForSelection(everything)),
        isTrue,
      );
    });
  });

  test('no text field or selectable text sets its own selection boxes, and '
      'message text is the only selection area', () {
    final ownBoxes = <String>[];
    final areas = <String>[];
    for (final file in Directory('lib').listSync(recursive: true)) {
      if (file is! File || !file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync();
      if (source.contains('selectionHeightStyle:') ||
          source.contains('selectionWidthStyle:')) {
        ownBoxes.add(file.path);
      }
      if (RegExp(r'\b(SelectionArea|SelectableRegion)\(').hasMatch(source)) {
        areas.add(file.path);
      }
    }

    expect(ownBoxes, isEmpty);
    expect(areas, ['lib/pages/chat_room/message_text/message_text.dart']);
  });
}

List<TextBox> _tightBoxes(RenderEditable editable, TextSelection selection) {
  final style = editable.selectionHeightStyle;
  editable.selectionHeightStyle = ui.BoxHeightStyle.tight;
  final boxes = editable.getBoxesForSelection(selection);
  editable.selectionHeightStyle = style;
  return boxes;
}

class _MixedController extends TextEditingController {
  _MixedController() : super(text: _mixed.toPlainText());

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) => TextSpan(style: style, children: _mixed.children);
}
