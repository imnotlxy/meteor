import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/code_highlight.dart';

/// The colors of the tokens of highlighted code on one kind of ground.
@immutable
class CodePalette {
  const CodePalette({
    required this.keyword,
    required this.string,
    required this.comment,
    required this.number,
    required this.type,
    required this.function,
    required this.constant,
    required this.punctuation,
    required this.inserted,
    required this.deleted,
  });

  final Color keyword;
  final Color string;
  final Color comment;
  final Color number;
  final Color type;
  final Color function;

  /// Constants, and the properties and keys that name a value.
  final Color constant;
  final Color punctuation;

  /// Lines a diff adds and removes.
  final Color inserted;
  final Color deleted;

  Color of(CodeToken token) => switch (token) {
    CodeToken.keyword => keyword,
    CodeToken.string => string,
    CodeToken.comment => comment,
    CodeToken.number => number,
    CodeToken.type => type,
    CodeToken.function => function,
    CodeToken.constant || CodeToken.property => constant,
    CodeToken.punctuation => punctuation,
    CodeToken.inserted => inserted,
    CodeToken.deleted => deleted,
  };

  static CodePalette lerp(CodePalette a, CodePalette b, double t) {
    return CodePalette(
      keyword: Color.lerp(a.keyword, b.keyword, t)!,
      string: Color.lerp(a.string, b.string, t)!,
      comment: Color.lerp(a.comment, b.comment, t)!,
      number: Color.lerp(a.number, b.number, t)!,
      type: Color.lerp(a.type, b.type, t)!,
      function: Color.lerp(a.function, b.function, t)!,
      constant: Color.lerp(a.constant, b.constant, t)!,
      punctuation: Color.lerp(a.punctuation, b.punctuation, t)!,
      inserted: Color.lerp(a.inserted, b.inserted, t)!,
      deleted: Color.lerp(a.deleted, b.deleted, t)!,
    );
  }
}

/// Syntax colors of code blocks, which no [ColorScheme] role carries. Code
/// sits on bubbles of either brightness in both modes, since the user's own
/// bubbles are the inverse of the others, so each mode has a palette for
/// either ground.
@immutable
class CodeColors extends ThemeExtension<CodeColors> {
  const CodeColors({required this.onLight, required this.onDark});

  /// Dark enough for the accent-colored own bubbles of the dark mode, the
  /// darkest light ground there is.
  static const _ink = CodePalette(
    keyword: Color(0xFF8E1538),
    string: Color(0xFF0B4F2C),
    comment: Color(0xFF4A4F55),
    number: Color(0xFF7A3300),
    type: Color(0xFF005466),
    function: Color(0xFF5B2A9E),
    constant: Color(0xFF0B439A),
    punctuation: Color(0xFF3C4043),
    inserted: Color(0xFF0B4F2C),
    deleted: Color(0xFF8E1538),
  );

  /// Pale enough for the accent-colored own bubbles of the light mode,
  /// which are only as dark as a mid tone.
  static const _pastel = CodePalette(
    keyword: Color(0xFFFFD9E2),
    string: Color(0xFFCFF5D8),
    comment: Color(0xFFDDE1E6),
    number: Color(0xFFFFDDC2),
    type: Color(0xFFC4F1F9),
    function: Color(0xFFE9DDFF),
    constant: Color(0xFFD6E3FF),
    punctuation: Color(0xFFE8EAED),
    inserted: Color(0xFFCFF5D8),
    deleted: Color(0xFFFFD9E2),
  );

  /// For the neutral dark bubbles of the dark mode.
  static const _bright = CodePalette(
    keyword: Color(0xFFFFA0B4),
    string: Color(0xFF8FD9A0),
    comment: Color(0xFFB2B7BC),
    number: Color(0xFFFFB37A),
    type: Color(0xFF6FD3E6),
    function: Color(0xFFC9A8FF),
    constant: Color(0xFF8FB8FF),
    punctuation: Color(0xFFBDC1C6),
    inserted: Color(0xFF8FD9A0),
    deleted: Color(0xFFFFA0B4),
  );

  static const light = CodeColors(onLight: _ink, onDark: _pastel);
  static const dark = CodeColors(onLight: _ink, onDark: _bright);

  /// For code on a light ground, whose plain text is dark.
  final CodePalette onLight;

  /// For code on a dark ground.
  final CodePalette onDark;

  /// The palette for code whose plain text is [foreground], which tells the
  /// brightness of the ground it was chosen for.
  CodePalette on(Color foreground) {
    return switch (ThemeData.estimateBrightnessForColor(foreground)) {
      Brightness.light => onDark,
      Brightness.dark => onLight,
    };
  }

  static CodeColors of(BuildContext context) {
    final theme = Theme.of(context);
    return theme.extension<CodeColors>() ??
        switch (theme.brightness) {
          Brightness.light => light,
          Brightness.dark => dark,
        };
  }

  @override
  CodeColors copyWith({CodePalette? onLight, CodePalette? onDark}) {
    return CodeColors(
      onLight: onLight ?? this.onLight,
      onDark: onDark ?? this.onDark,
    );
  }

  @override
  CodeColors lerp(CodeColors? other, double t) {
    if (other == null) {
      return this;
    }
    return CodeColors(
      onLight: CodePalette.lerp(onLight, other.onLight, t),
      onDark: CodePalette.lerp(onDark, other.onDark, t),
    );
  }
}
