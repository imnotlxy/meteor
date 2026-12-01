import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/highlight/code_highlighter.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/code_colors.dart';

import '../../support/message_documents.dart';

const _code = 'let s = "中😀"; // 完\nlet n = 7;';
const _html =
    '<p>see</p>\n'
    '<pre><code class="language-rust">$_code\n</code></pre>\n';

const _darkText = Color(0xFF101010);
const _lightText = Color(0xFFF0F0F0);

ChatMessage _message(String html) => ChatMessage(
  id: 'message',
  senderId: '@alice:localhost',
  senderName: 'Alice',
  body: 'unused',
  formattedBody: html,
  timestamp: DateTime.utc(2026),
);

void main() {
  readHtmlWithoutDocuments();
  Future<void> pump(
    WidgetTester tester, {
    String html = _html,
    Brightness brightness = Brightness.light,
    Color foreground = _darkText,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: appLocalizationsDelegates,
        theme: buildAppTheme(
          colorScheme: buildAppColorScheme(
            seedColor: const Color(0xFF1976D2),
            brightness: brightness,
            usePureBackground: false,
          ),
        ),
        home: Scaffold(
          body: messageTextForTesting(
            text: 'unused',
            formattedText: html,
            style: TextStyle(color: foreground),
          ),
        ),
      ),
    );
    // A change of theme is animated.
    await tester.pumpAndSettle();
  }

  /// The pieces of all text on screen that are not in [foreground], with
  /// their colors.
  List<(String, Color)> coloredPieces(WidgetTester tester, Color foreground) {
    final pieces = <(String, Color)>[];
    void visit(InlineSpan span, TextStyle inherited) {
      if (span is! TextSpan) {
        return;
      }
      final style = inherited.merge(span.style);
      final text = span.text;
      final color = style.color;
      if (text != null && color != null && color != foreground) {
        expect(span.style?.fontWeight, isNull);
        expect(style.fontStyle, isNull);
        if (pieces.lastOrNull case (final before, final sameColor)
            when sameColor == color) {
          pieces.last = (before + text, color);
        } else {
          pieces.add((text, color));
        }
      } else if (text != null) {
        // Plain text between two tokens of one color keeps them apart.
        pieces.add(('', foreground));
      }
      for (final child in span.children ?? const <InlineSpan>[]) {
        visit(child, style);
      }
    }

    for (final richText in tester.widgetList<RichText>(find.byType(RichText))) {
      visit(richText.text, const TextStyle());
    }
    return [
      for (final piece in pieces)
        if (piece.$1.isNotEmpty) piece,
    ];
  }

  List<(String, Color)> expectedPieces(CodePalette palette) => [
    ('let', palette.keyword),
    ('=', palette.punctuation),
    ('"中😀"', palette.string),
    (';', palette.punctuation),
    ('// 完', palette.comment),
    ('let', palette.keyword),
    ('=', palette.punctuation),
    ('7', palette.number),
    (';', palette.punctuation),
  ];

  testWidgets('tokens take the colors of the palette for the ground', (
    tester,
  ) async {
    await pump(tester);
    expect(
      coloredPieces(tester, _darkText),
      expectedPieces(CodeColors.light.onLight),
    );

    await pump(tester, foreground: _lightText);
    expect(
      coloredPieces(tester, _lightText),
      expectedPieces(CodeColors.light.onDark),
    );

    await pump(tester, brightness: Brightness.dark, foreground: _lightText);
    expect(
      coloredPieces(tester, _lightText),
      expectedPieces(CodeColors.dark.onDark),
    );

    await pump(tester, brightness: Brightness.dark);
    expect(
      coloredPieces(tester, _darkText),
      expectedPieces(CodeColors.dark.onLight),
    );
  });

  testWidgets('highlighting leaves the text as it is', (tester) async {
    await pump(tester);
    expect(find.text('see\n\n$_code', findRichText: true), findsOneWidget);
  });

  testWidgets('a block in a quote is highlighted too', (tester) async {
    await pump(tester, html: '<blockquote>$_html</blockquote><p>so</p>');
    expect(
      coloredPieces(tester, _darkText),
      expectedPieces(CodeColors.light.onLight),
    );
  });

  testWidgets('every block with the same code is highlighted', (tester) async {
    await pump(tester, html: '$_html<p>and</p>$_html');
    final once = expectedPieces(CodeColors.light.onLight);
    expect(coloredPieces(tester, _darkText), [...once, ...once]);
  });

  testWidgets('the language is found by an alias in any case', (tester) async {
    for (final name in ['rs', 'RUST', 'Rs']) {
      await pump(
        tester,
        html: _html.replaceFirst('language-rust', 'language-$name'),
      );
      expect(
        coloredPieces(tester, _darkText),
        expectedPieces(CodeColors.light.onLight),
        reason: name,
      );
    }
  });

  testWidgets('the first language a block names is the one it is read as', (
    tester,
  ) async {
    await pump(
      tester,
      html: _html.replaceFirst(
        'class="language-rust"',
        'class="hljs language-rust language-json"',
      ),
    );
    expect(
      coloredPieces(tester, _darkText),
      expectedPieces(CodeColors.light.onLight),
    );

    await pump(
      tester,
      html: _html.replaceFirst(
        'class="language-rust"',
        'class="language-brainfuck language-rust"',
      ),
    );
    expect(coloredPieces(tester, _darkText), isEmpty);
  });

  testWidgets('only blocks that name a known language are colored', (
    tester,
  ) async {
    for (final html in [
      _html.replaceFirst('language-rust', 'language-brainfuck'),
      _html.replaceFirst('language-rust', 'rust'),
      _html.replaceFirst(' class="language-rust"', ''),
      _html.replaceFirst('<pre>', '<pre>fn '),
      _html.replaceFirst(_code, 'let <b>s</b> = 1;'),
      '<p><code class="language-rust">$_code</code></p>',
    ]) {
      await pump(tester, html: html);
      expect(coloredPieces(tester, _darkText), isEmpty, reason: html);
    }
  });

  testWidgets('a block past the length limit stays plain', (tester) async {
    String block(int length) =>
        '<pre><code class="language-rust">${'1 ' * (length ~/ 2)}'
        '${length.isOdd ? '2' : ''}</code></pre>';

    await pump(tester, html: block(maximumHighlightedCodeLength));
    final pieces = coloredPieces(tester, _darkText);
    expect(pieces, hasLength(maximumHighlightedCodeLength ~/ 2));
    expect(pieces.first, ('1', CodeColors.light.onLight.number));

    await pump(tester, html: block(maximumHighlightedCodeLength + 1));
    expect(coloredPieces(tester, _darkText), isEmpty);
  });

  Widget shown(String html) => MaterialApp(
    localizationsDelegates: appLocalizationsDelegates,
    theme: buildAppTheme(
      colorScheme: buildAppColorScheme(
        seedColor: const Color(0xFF1976D2),
        brightness: Brightness.light,
        usePureBackground: false,
      ),
    ),
    home: Scaffold(
      body: messageTextForTesting(
        text: 'unused',
        formattedText: html,
        style: const TextStyle(color: _darkText),
      ),
    ),
  );

  List<(String, Color)> piecesWithLastNumber(String number) => [
    ...expectedPieces(CodeColors.light.onLight).take(7),
    (number, CodeColors.light.onLight.number),
    (';', CodeColors.light.onLight.punctuation),
  ];

  testWidgets('a block of a message that arrived is colored from the first '
      'frame it is shown in', (tester) async {
    final html = _html.replaceFirst('7', '8');
    MessageDocumentCache.instance.prepare([_message(html)]);
    await tester.pumpWidget(shown(html));
    expect(coloredPieces(tester, _darkText), piecesWithLastNumber('8'));
  });

  testWidgets('the frame that first shows a block no one prepared does not '
      'read its code', (tester) async {
    final html = _html.replaceFirst('7', '9');
    await tester.pumpWidget(shown(html));
    expect(coloredPieces(tester, _darkText), isEmpty);
    expect(
      find.text('see\n\n${_code.replaceFirst('7', '9')}', findRichText: true),
      findsOneWidget,
    );

    await tester.pump();
    expect(coloredPieces(tester, _darkText), piecesWithLastNumber('9'));
  });

  testWidgets('code the sender colored keeps that color', (tester) async {
    const senderColor = Color(0xFFFF0000);
    await pump(tester, html: '<span data-mx-color="#ff0000">$_html</span>');
    expect(coloredPieces(tester, _darkText).map((piece) => piece.$2).toSet(), {
      senderColor,
    });
  });
}
