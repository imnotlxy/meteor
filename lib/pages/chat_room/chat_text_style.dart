/// Text styles of the chat room, scaled by the chat font scale setting.
library;

import 'package:material_ui/material_ui.dart';

TextStyle scaledChatTextStyle(TextStyle style, double fontScale) {
  final fontSize = style.fontSize;
  if (fontSize == null || (fontScale - 1).abs() < 0.005) {
    return style;
  }
  return style.copyWith(fontSize: fontSize * fontScale);
}

TextStyle? scaledChatTextStyleOrNull(TextStyle? style, double fontScale) {
  if (style == null) {
    return null;
  }
  return scaledChatTextStyle(style, fontScale);
}

class MessageTextStyles {
  final TextStyle outgoingBodyStyle;
  final TextStyle incomingBodyStyle;
  final TextStyle senderStyle;
  final TextStyle systemStyle;
  final TextStyle daySeparatorStyle;

  /// Uncolored base style for bubble footers; the bubble tints it to match
  /// its own foreground.
  final TextStyle timestampStyle;

  const MessageTextStyles({
    required this.outgoingBodyStyle,
    required this.incomingBodyStyle,
    required this.senderStyle,
    required this.systemStyle,
    required this.daySeparatorStyle,
    required this.timestampStyle,
  });

  static TextStyle timestampStyleFor(
    TextTheme textTheme,
    double chatFontScale,
  ) {
    return scaledChatTextStyle(
      textTheme.labelSmall ?? const TextStyle(),
      chatFontScale,
    ).copyWith(height: 1.2, letterSpacing: 0);
  }

  static TextStyle daySeparatorStyleFor(
    TextTheme textTheme,
    ColorScheme colorScheme,
    double chatFontScale,
  ) {
    return scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    ).copyWith(color: colorScheme.onSurfaceVariant, height: 1.2);
  }

  factory MessageTextStyles.fromContext(
    BuildContext context,
    double chatFontScale,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final bodyBaseStyle = scaledChatTextStyle(
      textTheme.bodyMedium ?? const TextStyle(),
      chatFontScale,
    );
    final senderBaseStyle = scaledChatTextStyle(
      textTheme.labelMedium ?? const TextStyle(),
      chatFontScale,
    );

    return MessageTextStyles(
      outgoingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onPrimary,
        height: 1.3,
      ),
      incomingBodyStyle: bodyBaseStyle.copyWith(
        color: colorScheme.onSurface,
        height: 1.3,
      ),
      senderStyle: senderBaseStyle.copyWith(
        color: colorScheme.onSurfaceVariant,
        fontWeight: FontWeight.w600,
      ),
      systemStyle:
          scaledChatTextStyle(
            textTheme.bodySmall ?? const TextStyle(),
            chatFontScale,
          ).copyWith(
            color: colorScheme.onSurfaceVariant,
            fontWeight: FontWeight.w500,
            height: 1.35,
            fontStyle: FontStyle.normal,
          ),
      daySeparatorStyle: daySeparatorStyleFor(
        textTheme,
        colorScheme,
        chatFontScale,
      ),
      timestampStyle: timestampStyleFor(textTheme, chatFontScale),
    );
  }
}
