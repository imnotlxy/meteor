import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/widgets/formatting_text_field.dart';

class _Composer extends StatefulWidget {
  const _Composer({required this.controller});

  final FormattingTextEditingController controller;

  @override
  State<_Composer> createState() => _ComposerState();
}

class _ComposerState extends State<_Composer> {
  late final FocusNode _focusNode = FocusNode(onKeyEvent: _handleKeyEvent);

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final action = formatActionForKeyEvent(event);
    if (action == null || !widget.controller.hasFormattableSelection) {
      return KeyEventResult.ignored;
    }
    applyFormatAction(context, widget.controller, action, focusNode: node);
    return KeyEventResult.handled;
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  void _onAction(FormatAction action) {
    applyFormatAction(
      context,
      widget.controller,
      action,
      focusNode: _focusNode,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        FormattingToolbar(controller: widget.controller, onAction: _onAction),
        TextField(
          controller: widget.controller,
          focusNode: _focusNode,
          autofocus: true,
          maxLines: 3,
          contextMenuBuilder: (context, editableTextState) =>
              FormattingContextMenu(
                editableTextState: editableTextState,
                onAction: _onAction,
              ),
        ),
      ],
    );
  }
}

Future<FormattingTextEditingController> _pumpComposer(
  WidgetTester tester,
  String text,
) async {
  final controller = FormattingTextEditingController(text: text);
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      home: Scaffold(body: _Composer(controller: controller)),
    ),
  );
  await tester.pump();
  return controller;
}

final l10n = lookupAppLocalizations(const Locale('en'));

void main() {
  group('FormattingTextEditingController', () {
    test('keeps spans in sync with edits made through value', () {
      final controller = FormattingTextEditingController(text: 'hello world');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 5,
      );
      controller.toggleFormat(TextFormat.bold);

      controller.value = const TextEditingValue(
        text: 'hello! world',
        selection: TextSelection.collapsed(offset: 6),
      );
      expect(controller.formattedText.spans, [
        const FormatSpan(TextFormat.bold, 0, 6),
      ]);

      controller.clear();
      expect(controller.formattedText.spans, isEmpty);
    });

    testWidgets('paints formatting into the field', (tester) async {
      final controller = FormattingTextEditingController(text: 'ab');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 1,
      );
      controller.toggleFormat(TextFormat.bold);
      late TextSpan span;
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          home: Builder(
            builder: (context) {
              span = controller.buildTextSpan(
                context: context,
                withComposing: false,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final children = span.children!.cast<TextSpan>();
      expect(children.map((child) => child.text), ['a', 'b']);
      expect(children.first.style?.fontWeight, FontWeight.w700);
      expect(children.last.style, isNull);
    });

    testWidgets('paints code in the monospace font with its fallback', (
      tester,
    ) async {
      final controller = FormattingTextEditingController(text: '变量 x');
      addTearDown(controller.dispose);
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 2,
      );
      controller.toggleFormat(TextFormat.code);
      late TextSpan span;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(
            extensions: const [
              AppFonts(
                emoji: 'Noto Color Emoji',
                monospace: 'DejaVu Sans Mono',
                monospaceFallback: ['Noto Sans Mono CJK SC'],
              ),
            ],
          ),
          localizationsDelegates: appLocalizationsDelegates,
          home: Builder(
            builder: (context) {
              span = controller.buildTextSpan(
                context: context,
                withComposing: false,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      final children = span.children!.cast<TextSpan>();
      expect(children.first.text, '变量');
      expect(children.first.style?.fontFamily, 'DejaVu Sans Mono');
      expect(children.first.style?.fontFamilyFallback, [
        'Noto Sans Mono CJK SC',
        'Noto Color Emoji',
      ]);
      expect(children.last.style, isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  testWidgets('selection menu offers formatting actions', (tester) async {
    final controller = await _pumpComposer(tester, 'make this bold');
    controller.selection = const TextSelection(baseOffset: 5, extentOffset: 9);
    await tester.pump();
    tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
    await tester.pumpAndSettle();

    expect(find.text('Bold'), findsNothing);
    await tester.tap(find.text('Format'));
    await tester.pumpAndSettle();
    for (final action in FormatAction.values) {
      expect(find.text(action.label(l10n)), findsOneWidget);
    }

    await tester.tap(find.text('Bold'));
    await tester.pumpAndSettle();
    expect(find.text('Format'), findsNothing);
    expect(controller.formattedText.spans, [
      const FormatSpan(TextFormat.bold, 5, 9),
    ]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('link action asks for a URL', (tester) async {
    final controller = await _pumpComposer(tester, 'open the docs');
    controller.selection = const TextSelection(baseOffset: 9, extentOffset: 13);
    await tester.pump();
    tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Format'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Link'));
    await tester.pumpAndSettle();

    expect(find.text('Add link'), findsOneWidget);
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      'example.com/docs',
    );
    await tester.tap(find.text('Apply'));
    await tester.pumpAndSettle();

    expect(controller.formattedText.spans, [
      const FormatSpan(TextFormat.link, 9, 13, url: 'https://example.com/docs'),
    ]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('keyboard shortcuts toggle formats on the selection', (
    tester,
  ) async {
    final controller = await _pumpComposer(tester, 'shortcut text');
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 8);
    await tester.pump();

    Future<void> press(LogicalKeyboardKey key, {bool shift = false}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(key);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    await press(LogicalKeyboardKey.keyB);
    await press(LogicalKeyboardKey.keyI);
    await press(LogicalKeyboardKey.keyU);
    await press(LogicalKeyboardKey.keyX, shift: true);
    await press(LogicalKeyboardKey.keyM, shift: true);
    await press(LogicalKeyboardKey.keyP, shift: true);
    expect(controller.text, 'shortcut text');
    expect(controller.formattedText.spans.map((span) => span.format).toSet(), {
      TextFormat.bold,
      TextFormat.italic,
      TextFormat.underline,
      TextFormat.strikethrough,
      TextFormat.code,
      TextFormat.spoiler,
    });

    await press(LogicalKeyboardKey.keyN, shift: true);
    expect(controller.formattedText.spans, isEmpty);

    await press(LogicalKeyboardKey.keyK);
    expect(find.text('Add link'), findsOneWidget);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('toolbar buttons toggle and reflect the selection', (
    tester,
  ) async {
    final controller = await _pumpComposer(tester, 'toolbar text');
    controller.selection = const TextSelection(baseOffset: 0, extentOffset: 7);
    await tester.pump();

    IconButton button(String label) => tester.widget<IconButton>(
      find.ancestor(
        of: find.byIcon(
          FormatAction.values.firstWhere((a) => a.label(l10n) == label).icon,
        ),
        matching: find.byType(IconButton),
      ),
    );

    expect(button('Italic').isSelected, isFalse);
    await tester.tap(find.byIcon(Icons.format_italic_rounded));
    await tester.pump();
    expect(controller.formattedText.spans, [
      const FormatSpan(TextFormat.italic, 0, 7),
    ]);
    expect(button('Italic').isSelected, isTrue);

    await tester.tap(find.byIcon(Icons.format_quote_rounded));
    await tester.pump();
    expect(controller.formattedText.spansOf(TextFormat.quote), [
      const FormatSpan(TextFormat.quote, 0, 12),
    ]);
  });

  testWidgets('spoiler toolbar button wraps the selection in a spoiler', (
    tester,
  ) async {
    final controller = await _pumpComposer(tester, 'the butler did it');
    controller.selection = const TextSelection(baseOffset: 4, extentOffset: 10);
    await tester.pump();

    await tester.tap(find.byIcon(Icons.visibility_off_rounded));
    await tester.pump();
    expect(controller.formattedText.spans, [
      const FormatSpan(TextFormat.spoiler, 4, 10),
    ]);

    final editable = tester.widget<EditableText>(find.byType(EditableText));
    final painted = editable.controller.buildTextSpan(
      context: tester.element(find.byType(EditableText)),
      withComposing: false,
    );
    TextStyle? spoilerStyle;
    painted.visitChildren((span) {
      if (span is TextSpan && span.text == 'butler') spoilerStyle = span.style;
      return true;
    });
    final colorScheme = Theme.of(tester.element(find.byType(EditableText)))
        .colorScheme;
    expect(spoilerStyle?.backgroundColor, colorScheme.tertiaryContainer);
  });

  test('normalizeLinkUrl adds a scheme and rejects junk', () {
    expect(normalizeLinkUrl(' example.com '), 'https://example.com');
    expect(normalizeLinkUrl('mailto:a@b.c'), 'mailto:a@b.c');
    expect(normalizeLinkUrl('http://x.example'), 'http://x.example');
    expect(normalizeLinkUrl('two words'), isNull);
    expect(normalizeLinkUrl(''), isNull);
  });
}
