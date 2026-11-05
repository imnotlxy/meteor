import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// UI colors come from the theme, so they follow the accent color and both
/// modes. Everything fixed lives in `lib/theme/`, apart from the seeds that
/// themes are built from.
void main() {
  const seedFiles = {
    'lib/app_settings.dart',
    'lib/services/system_accent_color.dart',
  };

  test('colors outside the theme come from the theme', () {
    final offenders = [
      for (final file in Directory('lib').listSync(recursive: true))
        if (file is File &&
            file.path.endsWith('.dart') &&
            !file.path.startsWith('lib/theme/') &&
            !seedFiles.contains(file.path))
          for (final line in hardcodedColorLines(file.readAsStringSync()))
            '${file.path}:$line',
    ];
    expect(offenders, isEmpty);
  });

  group('hardcodedColorLines', () {
    test('finds named colors, also split across lines', () {
      expect(hardcodedColorLines('final a = Colors.red;'), [1]);
      expect(hardcodedColorLines('final a = Colors\n    .red.shade100;'), [1]);
    });

    test('finds every way to construct a color', () {
      expect(hardcodedColorLines('final a = Color(0xFF000000);'), [1]);
      expect(hardcodedColorLines('final a = Color.fromARGB(1, 2, 3, 4);'), [1]);
      expect(hardcodedColorLines('final a = Color.fromRGBO(1, 2, 3, 1);'), [1]);
      expect(hardcodedColorLines('final a = Color.from(alpha: 1);'), [1]);
      expect(hardcodedColorLines('\nconst a = Color\n(\n  0xFF000000,\n);'), [
        2,
      ]);
    });

    test('finds colors interpolated into a string', () {
      expect(hardcodedColorLines(r"final a = 'x ${Colors.red} y';"), [1]);
    });

    test('allows the transparent color and theme lookups', () {
      expect(hardcodedColorLines('final a = Colors.transparent;'), isEmpty);
      expect(hardcodedColorLines('final a = colorScheme.primary;'), isEmpty);
      expect(hardcodedColorLines('final a = TrustColors.of(c);'), isEmpty);
      expect(hardcodedColorLines('final a = _BadgeColors.from(c);'), isEmpty);
      expect(hardcodedColorLines('Color pick(Color a) => a;'), isEmpty);
    });

    test('ignores comments and strings', () {
      const source = r'''
// Colors.red
/// Color(0xFF000000)
/* Colors.red /* Color(1) */ Colors.blue */
final a = 'Colors.red';
final b = "Color(0xFF000000) \" Colors.red";
final c = r'Colors.red\';
final d = """
Colors.red
""";
''';
      expect(hardcodedColorLines(source), isEmpty);
    });
  });
}

/// The 1-based lines of [source] where a hardcoded color starts.
List<int> hardcodedColorLines(String source) {
  final code = _DartCodeOnly(source).text;
  return [
    for (final match in _hardcodedColor.allMatches(code))
      '\n'.allMatches(code.substring(0, match.start)).length + 1,
  ];
}

final _hardcodedColor = RegExp(
  r'\bColors\s*\.\s*(?!transparent\b)\w|'
  r'\bColor\s*\(|'
  r'\bColor\s*\.\s*from\w*\s*\(',
);

/// Blanks the comments and string contents of Dart source, keeping every
/// offset and line. The `analyzer` package would do this exactly, but it is
/// not in the dependency tree, and adding it for one test would also grow the
/// lock file and the Flatpak's generated sources.
class _DartCodeOnly {
  _DartCodeOnly(this._source) {
    _readCode();
  }

  final String _source;
  final _output = StringBuffer();
  var _index = 0;

  String get text => _output.toString();

  bool get _atEnd => _index >= _source.length;

  bool _startsWith(String text) => _source.startsWith(text, _index);

  void _keep() => _output.write(_source[_index++]);

  void _blank([int count = 1]) {
    for (var i = 0; i < count && !_atEnd; i++) {
      _output.write(_source[_index++] == '\n' ? '\n' : ' ');
    }
  }

  /// Stops after the `}` closing an interpolation when [inInterpolation].
  void _readCode({bool inInterpolation = false}) {
    var braceDepth = 0;
    while (!_atEnd) {
      if (_startsWith('//')) {
        while (!_atEnd && !_startsWith('\n')) {
          _blank();
        }
      } else if (_startsWith('/*')) {
        _readBlockComment();
      } else if (_startsWith("r'") || _startsWith('r"')) {
        if (_isIdentifierEnd) {
          _keep();
        } else {
          _blank();
          _readString(raw: true);
        }
      } else if (_startsWith("'") || _startsWith('"')) {
        _readString(raw: false);
      } else if (inInterpolation && _startsWith('}') && braceDepth == 0) {
        _blank();
        return;
      } else {
        if (_startsWith('{')) {
          braceDepth++;
        } else if (_startsWith('}')) {
          braceDepth--;
        }
        _keep();
      }
    }
  }

  bool get _isIdentifierEnd =>
      _index > 0 && RegExp(r'\w').hasMatch(_source[_index - 1]);

  void _readBlockComment() {
    var depth = 0;
    do {
      if (_startsWith('/*')) {
        depth++;
        _blank(2);
      } else if (_startsWith('*/')) {
        depth--;
        _blank(2);
      } else {
        _blank();
      }
    } while (depth > 0 && !_atEnd);
  }

  void _readString({required bool raw}) {
    final quote = _source[_index];
    final delimiter = _startsWith(quote * 3) ? quote * 3 : quote;
    _blank(delimiter.length);
    while (!_atEnd) {
      if (_startsWith(delimiter)) {
        _blank(delimiter.length);
        return;
      } else if (!raw && _startsWith(r'\')) {
        _blank(2);
      } else if (!raw && _startsWith(r'${')) {
        _blank(2);
        _readCode(inInterpolation: true);
      } else {
        _blank();
      }
    }
  }
}
