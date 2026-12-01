import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';

import '../../support/message_documents.dart';

/// The message text estimate as it was before text units were cached, kept
/// verbatim so the cached estimate can be checked against it bit for bit.
class _LegacyEstimate {
  _LegacyEstimate(this._textScaler);

  final TextScaler _textScaler;

  double height(
    String text,
    TextStyle style, {
    required double maxWidth,
    required double? inlineFooterWidth,
  }) {
    final inlineFooterText = inlineFooterWidth == null
        ? ''
        : _inlineFooterEstimateText(inlineFooterWidth, style);
    return _estimateTextHeight(
      text + inlineFooterText,
      style,
      maxWidth: maxWidth,
    );
  }

  String _inlineFooterEstimateText(double footerWidth, TextStyle bodyStyle) {
    final unitWidth = _textScaler.scale(bodyStyle.fontSize ?? 14) * 0.56;
    final units = (footerWidth / unitWidth).ceil();
    return ' ' * units;
  }

  double _estimateTextHeight(
    String text,
    TextStyle style, {
    required double maxWidth,
    int? maxLines,
  }) {
    final fontSize = _textScaler.scale(style.fontSize ?? 14);
    final heightMultiplier = style.height ?? 1.2;
    final lineHeight = fontSize * heightMultiplier;
    final usableWidth = maxWidth.clamp(fontSize, double.infinity).toDouble();
    final unitsPerLine = (usableWidth / (fontSize * 0.56))
        .clamp(1, double.infinity)
        .toDouble();
    final estimatedLines = _estimateLineCount(text, unitsPerLine);
    final clampedLines = maxLines == null
        ? estimatedLines
        : estimatedLines.clamp(1, maxLines);
    return clampedLines * lineHeight;
  }

  int _estimateLineCount(String text, double unitsPerLine) {
    if (text.isEmpty) {
      return 1;
    }

    var lineCount = 0;
    for (final paragraph in text.split('\n')) {
      final units = _estimateTextUnits(paragraph);
      lineCount += (units / unitsPerLine).ceil().clamp(1, 1 << 20);
    }
    return lineCount;
  }

  double _estimateTextUnits(String text) {
    var units = 0.0;
    var unbrokenRunLength = 0;
    for (final rune in text.runes) {
      if (_isBreakRune(rune)) {
        unbrokenRunLength = 0;
      } else {
        unbrokenRunLength++;
      }

      if (_isWideRune(rune)) {
        units += 1.8;
      } else if (rune > 0xffff) {
        units += 1.4;
      } else if (unbrokenRunLength > 24) {
        units += 1.35;
      } else {
        units += 1.0;
      }
    }
    return units;
  }

  bool _isBreakRune(int rune) {
    return rune == 0x20 ||
        rune == 0x09 ||
        rune == 0x2f ||
        rune == 0x2d ||
        rune == 0x5f ||
        rune == 0x2e ||
        rune == 0x2c ||
        rune == 0x3a ||
        rune == 0x3b;
  }

  bool _isWideRune(int rune) {
    return (rune >= 0x1100 && rune <= 0x11ff) ||
        (rune >= 0x2e80 && rune <= 0xa4cf) ||
        (rune >= 0xac00 && rune <= 0xd7af) ||
        (rune >= 0xf900 && rune <= 0xfaff) ||
        (rune >= 0xff00 && rune <= 0xffef);
  }
}

/// Scales every size but 1 by half again, so it agrees with no scaling on
/// `scale(1)` only.
class _NonlinearTextScaler extends TextScaler {
  const _NonlinearTextScaler();

  @override
  double scale(double fontSize) => fontSize == 1 ? 1 : fontSize * 1.5;

  @override
  double get textScaleFactor => 1;
}

/// The neighbouring double of a positive [value] in [direction].
double _adjacent(double value, int direction) {
  final bits = Float64List.fromList([value]);
  Int64List.view(bits.buffer)[0] += direction;
  return bits[0];
}

ChatMessage _message(
  String body, {
  bool isEdited = false,
  String? formattedBody,
}) => ChatMessage.fromJson({
  'formattedBody': ?formattedBody,
  'id': '\$${body.hashCode}',
  'content': {'kind': 'text'},
  'senderId': '@tpl1:localhost',
  'senderName': 'tpl1',
  'body': body,
  'timestampMillis': 1700000000000,
  'isMe': false,
  'isHighlighted': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': false,
  'canPin': false,
  'canReact': false,
  'isEdited': isEdited,
  'reactions': <Object>[],
  'readReceipts': <Object>[],
});

void main() {
  readHtmlWithoutDocuments();
  late BuildContext context;

  Future<void> pumpContext(
    WidgetTester tester, {
    TextScaler textScaler = TextScaler.noScaling,
    TextStyle? bodyMedium,
    TextStyle? labelSmall,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        themeAnimationStyle: AnimationStyle.noAnimation,
        theme: ThemeData(
          textTheme: TextTheme(bodyMedium: bodyMedium, labelSmall: labelSmall),
        ),
        home: MediaQuery(
          data: const MediaQueryData().copyWith(textScaler: textScaler),
          child: Builder(
            builder: (builderContext) {
              context = builderContext;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
  }

  double legacyHeight(
    ({
      double height,
      bool reusedTextUnits,
      String text,
      TextStyle style,
      TextScaler textScaler,
      double inlineFooterWidth,
      int layoutFingerprint,
    })
    estimate, {
    required double maxWidth,
    required bool inlineFooter,
  }) {
    return _LegacyEstimate(estimate.textScaler).height(
      estimate.text,
      estimate.style,
      maxWidth: maxWidth,
      inlineFooterWidth: inlineFooter ? estimate.inlineFooterWidth : null,
    );
  }

  group('matches the estimate from before the cache bit for bit', () {
    final bodies = {
      'empty': '',
      'short': 'ok',
      'cjk': '今天下午三点在会议室讨论新版本的发布计划，请大家准时参加。' * 3,
      'korean': '안녕하세요 반갑습니다 ' * 6,
      'emoji': '😀🎉👍🏽🇨🇳 ' * 12,
      'long unbroken': 'a' * 300,
      'url': 'https://example.org/${'segment/' * 20}?query=${'x' * 80}',
      'paragraphs': 'first line\n\nthird line is a bit longer\n${'word ' * 40}',
      'trailing newline': 'ends with a newline\n',
      'mixed': 'Mixed 中文 and English 😀 text, with punctuation; ' * 5,
    };

    for (final textScaler in const [
      TextScaler.noScaling,
      TextScaler.linear(1.3),
      _NonlinearTextScaler(),
    ]) {
      testWidgets('with $textScaler', (tester) async {
        await pumpContext(tester, textScaler: textScaler);
        for (final MapEntry(key: name, value: body) in bodies.entries) {
          final message = _message(body, isEdited: name.length.isEven);
          for (final inlineFooter in [false, true]) {
            final probe = estimateMessageTextForTesting(
              context,
              message,
              maxWidth: 100,
              inlineFooter: inlineFooter,
            );
            final unitWidth = textScaler.scale(probe.style.fontSize!) * 0.56;
            final widths = [
              for (var width = 20.0; width <= 640; width += 0.75) width,
              // Widths where a line holds exactly a whole number of units,
              // and just either side of them, are where wrapping flips.
              for (var units = 1; units <= 80; units++) ...[
                units * unitWidth,
                _adjacent(units * unitWidth, -1),
                _adjacent(units * unitWidth, 1),
              ],
            ];
            for (final width in widths) {
              final estimate = estimateMessageTextForTesting(
                context,
                message,
                maxWidth: width,
                inlineFooter: inlineFooter,
              );
              expect(
                estimate.height,
                legacyHeight(
                  estimate,
                  maxWidth: width,
                  inlineFooter: inlineFooter,
                ),
                reason: '$name at width $width, inline footer $inlineFooter',
              );
            }
          }
        }
      });
    }
  });

  testWidgets('every input of text measurement invalidates the cache', (
    tester,
  ) async {
    final message = _message('${'cached across views ' * 8}\n${'x' * 90}');
    const maxWidth = 240.0;

    Future<
      ({
        double height,
        bool reusedTextUnits,
        String text,
        TextStyle style,
        TextScaler textScaler,
        double inlineFooterWidth,
        int layoutFingerprint,
      })
    >
    estimateWith({
      TextScaler textScaler = TextScaler.noScaling,
      TextStyle? bodyMedium,
      TextStyle? labelSmall,
    }) async {
      await pumpContext(
        tester,
        textScaler: textScaler,
        bodyMedium: bodyMedium,
        labelSmall: labelSmall,
      );
      final estimate = estimateMessageTextForTesting(
        context,
        message,
        maxWidth: maxWidth,
        inlineFooter: true,
      );
      expect(
        estimate.height,
        legacyHeight(estimate, maxWidth: maxWidth, inlineFooter: true),
      );
      return estimate;
    }

    await estimateWith(labelSmall: const TextStyle(fontSize: 13));
    final plain = await estimateWith(labelSmall: const TextStyle(fontSize: 13));
    expect(plain.reusedTextUnits, isTrue);

    final nonlinear = await estimateWith(
      textScaler: const _NonlinearTextScaler(),
      labelSmall: const TextStyle(fontSize: 13),
    );
    expect(nonlinear.reusedTextUnits, isFalse);
    expect(nonlinear.layoutFingerprint, isNot(plain.layoutFingerprint));

    final withFeatures = await estimateWith(
      labelSmall: const TextStyle(
        fontSize: 13,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
    );
    expect(withFeatures.reusedTextUnits, isFalse);
    expect(withFeatures.layoutFingerprint, isNot(plain.layoutFingerprint));

    final withVariations = await estimateWith(
      labelSmall: const TextStyle(
        fontSize: 13,
        fontFeatures: [FontFeature.tabularFigures()],
        fontVariations: [FontVariation.weight(500)],
      ),
    );
    expect(withVariations.reusedTextUnits, isFalse);
    expect(
      withVariations.layoutFingerprint,
      isNot(withFeatures.layoutFingerprint),
    );

    final bodyWithFeatures = await estimateWith(
      bodyMedium: const TextStyle(
        fontSize: 14,
        fontFeatures: [FontFeature.tabularFigures()],
      ),
      labelSmall: const TextStyle(
        fontSize: 13,
        fontFeatures: [FontFeature.tabularFigures()],
        fontVariations: [FontVariation.weight(500)],
      ),
    );
    expect(
      bodyWithFeatures.layoutFingerprint,
      isNot(withVariations.layoutFingerprint),
    );

    final recolored = await estimateWith(
      bodyMedium: const TextStyle(
        fontSize: 14,
        fontFeatures: [FontFeature.tabularFigures()],
        color: Color(0xff123456),
      ),
      labelSmall: const TextStyle(
        fontSize: 13,
        fontFeatures: [FontFeature.tabularFigures()],
        fontVariations: [FontVariation.weight(500)],
        color: Color(0xff654321),
      ),
    );
    expect(recolored.reusedTextUnits, isTrue);
    expect(recolored.layoutFingerprint, bodyWithFeatures.layoutFingerprint);
  });

  testWidgets('measures the plain body of HTML over the parsing budget', (
    tester,
  ) async {
    await pumpContext(tester);
    final overBudget = _message(
      'the plain body',
      formattedBody:
          '<span data-mx-spoiler>hidden</span>${'<blockquote>' * 5000}deep',
    );

    final estimate = estimateMessageTextForTesting(
      context,
      overBudget,
      maxWidth: 300,
      inlineFooter: true,
    );

    expect(estimate.text, 'the plain body');
  });
}
