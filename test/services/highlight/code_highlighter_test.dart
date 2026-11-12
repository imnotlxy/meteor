import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_highlighter.dart';

const _keyword = CodeToken.keyword;
const _string = CodeToken.string;
const _comment = CodeToken.comment;
const _number = CodeToken.number;
const _type = CodeToken.type;
const _function = CodeToken.function;
const _constant = CodeToken.constant;
const _property = CodeToken.property;
const _punctuation = CodeToken.punctuation;

/// The tokens of [code] other than punctuation, with their text.
List<(String, CodeToken)> _tokens(String language, String code) {
  final runs = CodeLanguage.named(language)!.highlight(code)!;
  return [
    for (var index = 0; index < runs.length; index += 3)
      if (runs[index + 2] != _punctuation.index)
        (
          code.substring(runs[index], runs[index + 1]),
          CodeToken.values[runs[index + 2]],
        ),
  ];
}

void main() {
  group('languages', () {
    test('are found by the names and aliases of highlight.js', () {
      const names = {
        'bash': ['bash', 'sh', 'zsh'],
        'shell': ['shell', 'console', 'shellsession'],
        'c': ['c', 'h'],
        'cpp': ['cpp', 'cc', 'c++', 'h++', 'hpp', 'hh', 'hxx', 'cxx'],
        'csharp': ['csharp', 'cs', 'c#'],
        'css': ['css'],
        'dart': ['dart'],
        'diff': ['diff', 'patch'],
        'go': ['go', 'golang'],
        'xml': [
          'xml',
          'html',
          'xhtml',
          'rss',
          'atom',
          'xjb',
          'xsd',
          'xsl',
          'plist',
          'wsf',
          'svg',
        ],
        'java': ['java', 'jsp'],
        'javascript': ['javascript', 'js', 'jsx', 'mjs', 'cjs'],
        'json': ['json', 'jsonc'],
        'kotlin': ['kotlin', 'kt', 'kts'],
        'lua': ['lua'],
        'markdown': ['markdown', 'md', 'mkdown', 'mkd'],
        'php': ['php'],
        'python': ['python', 'py', 'gyp', 'ipython'],
        'ruby': ['ruby', 'rb', 'gemspec', 'podspec', 'thor', 'irb'],
        'rust': ['rust', 'rs'],
        'sql': ['sql'],
        'swift': ['swift'],
        'ini': ['ini', 'toml'],
        'typescript': ['typescript', 'ts', 'tsx', 'mts', 'cts'],
        'yaml': ['yaml', 'yml'],
      };
      expect(CodeLanguage.values.map((language) => language.name), names.keys);
      for (final MapEntry(key: name, value: aliases) in names.entries) {
        for (final alias in aliases) {
          expect(CodeLanguage.named(alias)?.name, name, reason: alias);
        }
      }
    });

    test('are found whatever the case of the name', () {
      expect(CodeLanguage.named('Rust')?.name, 'rust');
      expect(CodeLanguage.named('JSON')?.name, 'json');
      expect(CodeLanguage.named('C#')?.name, 'csharp');
    });

    test('are not guessed from names they do not have', () {
      for (final name in ['brainfuck', '', 'rust ', 'text', 'plaintext']) {
        expect(CodeLanguage.named(name), isNull, reason: name);
      }
    });
  });

  group('highlight', () {
    test('leaves code past the length limit alone', () {
      final rust = CodeLanguage.named('rust')!;
      expect(maximumHighlightedCodeLength, 4096);
      expect(rust.highlight('1 ' * 2048), hasLength(3 * 2048));
      expect(rust.highlight('${'1 ' * 2048}1'), isNull);
    });

    test('counts the limit and its offsets in UTF-16 code units', () {
      final rust = CodeLanguage.named('rust')!;
      expect(rust.highlight('😀' * 2048), isEmpty);
      expect(rust.highlight('${'😀' * 2048}1'), isNull);
      expect(rust.highlight('"😀" 1'), [
        0,
        4,
        _string.index,
        5,
        6,
        _number.index,
      ]);
    });

    test('reports punctuation', () {
      expect(CodeLanguage.named('c')!.highlight('a = {1};'), [
        2,
        3,
        _punctuation.index,
        4,
        5,
        _punctuation.index,
        5,
        6,
        _number.index,
        6,
        8,
        _punctuation.index,
      ]);
    });

    test('has nothing to say about empty code', () {
      for (final language in CodeLanguage.values) {
        expect(language.highlight(''), isEmpty);
        expect(language.highlight(' \n\t'), isEmpty);
      }
    });
  });

  group('tokens', () {
    test('Rust', () {
      expect(
        _tokens(
          'rust',
          '/// Doc\n'
              "pub struct Point<'a> { x: f64, name: &'a str }\n"
              "fn norm(&self) -> f64 { let c = 'x'; "
              r'println!("{}", r#"raw "q""#); '
              '(self.x * 2.0_f64).sqrt() /* b /* n */ c */ }\n'
              'const MAX: u32 = 0xff; let ok = Some(true);',
        ),
        [
          ('/// Doc', _comment),
          ('pub', _keyword),
          ('struct', _keyword),
          ('Point', _type),
          ("'a", _type),
          ('f64', _type),
          ("'a", _type),
          ('str', _type),
          ('fn', _keyword),
          ('norm', _function),
          ('self', _keyword),
          ('f64', _type),
          ('let', _keyword),
          ("'x'", _string),
          ('println', _function),
          ('"{}"', _string),
          ('r#"raw "q""#', _string),
          ('self', _keyword),
          ('x', _property),
          ('2.0_f64', _number),
          ('sqrt', _function),
          ('/* b /* n */ c */', _comment),
          ('const', _keyword),
          ('MAX', _constant),
          ('u32', _type),
          ('0xff', _number),
          ('let', _keyword),
          ('Some', _function),
          ('true', _constant),
        ],
      );
    });

    test('Python', () {
      expect(
        _tokens(
          'python',
          'import os\n'
              '@decorator\n'
              'class Foo(Base):\n'
              '    """Doc\n    string"""\n'
              '    def run(self, n: int = 3) -> None:\n'
              "        x = f\"a{n}\" + r'\\d'  # comment\n"
              '        return None if x else True',
        ),
        [
          ('import', _keyword),
          ('@decorator', _function),
          ('class', _keyword),
          ('Foo', _type),
          ('Base', _type),
          ('"""Doc\n    string"""', _string),
          ('def', _keyword),
          ('run', _function),
          ('self', _constant),
          ('int', _type),
          ('3', _number),
          ('None', _constant),
          ('f"a{n}"', _string),
          (r"r'\d'", _string),
          ('# comment', _comment),
          ('return', _keyword),
          ('None', _constant),
          ('if', _keyword),
          ('else', _keyword),
          ('True', _constant),
        ],
      );
    });

    test('TypeScript and JavaScript', () {
      const code =
          'interface User { id: number }\n'
          'export async function load<T>(url: string): Promise<T> {\n'
          '  const r = await fetch(`\${url}/x`); // c\n'
          '  return r.json() as T ?? null;\n'
          '}';
      expect(_tokens('ts', code), [
        ('interface', _keyword),
        ('User', _type),
        ('number', _type),
        ('export', _keyword),
        ('async', _keyword),
        ('function', _keyword),
        ('T', _type),
        ('string', _type),
        ('Promise', _type),
        ('T', _type),
        ('const', _keyword),
        ('await', _keyword),
        ('fetch', _function),
        (r'`${url}/x`', _string),
        ('// c', _comment),
        ('return', _keyword),
        ('json', _function),
        ('as', _keyword),
        ('T', _type),
        ('null', _constant),
      ]);
      expect(_tokens('js', 'let a = x.b ? 1 : undefined;'), [
        ('let', _keyword),
        ('b', _property),
        ('1', _number),
        ('undefined', _constant),
      ]);
    });

    test('JSON tells keys from other strings', () {
      expect(_tokens('json', '{"a": [1, 2.5e3, true, null], "b" : "d\\"e"}'), [
        ('"a"', _property),
        ('1', _number),
        ('2.5e3', _number),
        ('true', _constant),
        ('null', _constant),
        ('"b"', _property),
        (r'"d\"e"', _string),
      ]);
    });

    test('Diff goes by the start of each line', () {
      expect(
        _tokens(
          'diff',
          'diff --git a/a b/a\n'
              'index 1..2\n'
              '--- a/a\n'
              '+++ b/a\n'
              '@@ -1,2 +1,2 @@ fn x\n'
              ' same - not + these\n'
              '-old\n'
              '+new',
        ),
        [
          ('diff --git a/a b/a', _comment),
          ('index 1..2', _comment),
          ('--- a/a', _comment),
          ('+++ b/a', _comment),
          ('@@ -1,2 +1,2 @@ fn x', _function),
          ('-old', CodeToken.deleted),
          ('+new', CodeToken.inserted),
        ],
      );
    });

    test('Markdown marks headings, code and emphasis', () {
      expect(
        CodeLanguage.named('md')!.highlight(
          '# Title\n'
          'Some *em* and `code` [link](http://x).\n'
          '```rust\nfn x() {}\n```',
        ),
        [
          0,
          7,
          _keyword.index,
          13,
          14,
          _punctuation.index,
          16,
          17,
          _punctuation.index,
          22,
          28,
          _string.index,
          29,
          30,
          _punctuation.index,
          34,
          36,
          _punctuation.index,
          36,
          44,
          _string.index,
          44,
          45,
          _punctuation.index,
          47,
          68,
          _string.index,
        ],
      );
      expect(_tokens('markdown', 'a ` b `` c'), isEmpty);
      expect(_tokens('markdown', 'a `` b ` c `` d'), [
        ('`` b ` c ``', _string),
      ]);
    });

    test('HTML and XML, with the script and style in them', () {
      expect(
        _tokens(
          'html',
          '<!DOCTYPE html>\n'
              '<div class="a" id=b><!-- c -->'
              '<script>let x = "1";</script>'
              '<style>a{color:#fff}</style>&amp; text</div>',
        ),
        [
          ('<!DOCTYPE html>', _constant),
          ('div', _keyword),
          ('class', _property),
          ('"a"', _string),
          ('id', _property),
          ('b', _string),
          ('<!-- c -->', _comment),
          ('script', _keyword),
          ('let', _keyword),
          ('"1"', _string),
          ('script', _keyword),
          ('style', _keyword),
          ('a', _keyword),
          ('color', _property),
          ('#fff', _number),
          ('style', _keyword),
          ('&amp;', _constant),
          ('div', _keyword),
        ],
      );
      expect(_tokens('xml', '<?xml version="1.0"?><a:b c="d"/>'), [
        ('<?xml version="1.0"?>', _constant),
        ('a:b', _keyword),
        ('c', _property),
        ('"d"', _string),
      ]);
    });

    test('CSS tells selectors from declarations', () {
      expect(
        _tokens(
          'css',
          '@media (max-width: 10px) { .a > #b:hover, a[href] '
              '{ color: #fff; margin: -1px 2em; background: url("x") '
              '!important } } /* c */',
        ),
        [
          ('@media', _keyword),
          ('max-width', _property),
          ('10px', _number),
          ('.a', _type),
          ('#b', _type),
          ('hover', _function),
          ('a', _keyword),
          ('href', _property),
          ('color', _property),
          ('#fff', _number),
          ('margin', _property),
          ('-1px', _number),
          ('2em', _number),
          ('background', _property),
          ('url', _function),
          ('"x"', _string),
          ('!important', _keyword),
          ('/* c */', _comment),
        ],
      );
    });

    test('TOML', () {
      expect(
        _tokens(
          'toml',
          '# c\n'
              '[package]\n'
              'name = "x"\n'
              'd = 2024-01-01\n'
              't = { a = true, b = [1, 2.5] }',
        ),
        [
          ('# c', _comment),
          ('[package]', _type),
          ('name', _property),
          ('"x"', _string),
          ('d', _property),
          ('2024-01-01', _number),
          ('t', _property),
          ('a', _property),
          ('true', _constant),
          ('b', _property),
          ('1', _number),
          ('2.5', _number),
        ],
      );
    });

    test('YAML', () {
      expect(
        _tokens(
          'yaml',
          '# c\n'
              'key: value\n'
              'list:\n'
              '  - a: 1\n'
              '  - "q": true\n'
              'anchor: &x !tag foo\n'
              'text: |\n'
              '  block\n'
              'next: *x',
        ),
        [
          ('# c', _comment),
          ('key', _property),
          ('list', _property),
          ('a', _property),
          ('1', _number),
          ('"q"', _property),
          ('true', _constant),
          ('anchor', _property),
          ('&x', _constant),
          ('!tag', _type),
          ('text', _property),
          ('  block', _string),
          ('next', _property),
          ('*x', _constant),
        ],
      );
    });

    test('Bash', () {
      expect(
        _tokens(
          'sh',
          '#!/bin/bash\n'
              'for f in *.txt; do echo "\$f \${HOME}" \'x\' \$1 a#b # c\n'
              'done',
        ),
        [
          ('#!/bin/bash', _comment),
          ('for', _keyword),
          ('in', _keyword),
          ('do', _keyword),
          ('echo', _function),
          (r'"$f ${HOME}"', _string),
          ("'x'", _string),
          (r'$1', _property),
          ('# c', _comment),
          ('done', _keyword),
        ],
      );
    });

    test('SQL whatever the case of its words', () {
      expect(
        _tokens('sql', "select a, COUNT(*) From t where x = 'it''s' -- c"),
        [
          ('select', _keyword),
          ('COUNT', _function),
          ('From', _keyword),
          ('where', _keyword),
          ("'it''s'", _string),
          ('-- c', _comment),
        ],
      );
    });

    test('C and C++', () {
      expect(
        _tokens(
          'c',
          '#include <stdio.h>\n'
              "int main(void) { char c = '\\n'; "
              'printf("%d\\n", 0x1F); return 0; } // c',
        ),
        [
          ('#include', _keyword),
          ('<stdio.h>', _string),
          ('int', _type),
          ('main', _function),
          ('void', _type),
          ('char', _type),
          (r"'\n'", _string),
          ('printf', _function),
          (r'"%d\n"', _string),
          ('0x1F', _number),
          ('return', _keyword),
          ('0', _number),
          ('// c', _comment),
        ],
      );
      expect(_tokens('c++', 'class A : public B { auto x = nullptr; };'), [
        ('class', _keyword),
        ('A', _type),
        ('public', _keyword),
        ('auto', _keyword),
        ('nullptr', _constant),
      ]);
    });

    test('a string ends with its line unless its quotes span lines', () {
      expect(_tokens('js', '"open\nlet'), [
        ('"open', _string),
        ('let', _keyword),
      ]);
      expect(_tokens('js', '`open\nlet'), [('`open\nlet', _string)]);
      expect(_tokens('python', "'''open\nlet"), [("'''open\nlet", _string)]);
      expect(_tokens('go', '/* open\nfunc'), [('/* open\nfunc', _comment)]);
    });

    test('a backslash keeps a quote in raw Python text of every quote', () {
      const tail = [
        ('print', _function),
        ('True', _constant),
        ('# tail', _comment),
      ];
      expect(_tokens('python', r'''pattern = r"\""; print(True) # tail'''), [
        (r'''r"\""''', _string),
        ...tail,
      ]);
      expect(_tokens('python', r"""pattern = r'\''; print(True) # tail"""), [
        (r"""r'\''""", _string),
        ...tail,
      ]);
      expect(
        _tokens('python', 'pattern = r"""a\\"""b\n"c"""; print(True) # tail'),
        [('r"""a\\"""b\n"c"""', _string), ...tail],
      );
      expect(
        _tokens('python', "pattern = rb'''a\\'''b\n'c'''; print(True) # tail"),
        [("rb'''a\\'''b\n'c'''", _string), ...tail],
      );
      expect(_tokens('py', r'''p = r"\\"; print(True) # tail'''), [
        (r'''r"\\"''', _string),
        ...tail,
      ]);
    });

    test('raw Dart and Rust text ends at the first quote', () {
      expect(_tokens('dart', r'''final p = r"\"; print(true); // tail'''), [
        ('final', _keyword),
        (r'''r"\"''', _string),
        ('print', _function),
        ('true', _constant),
        ('// tail', _comment),
      ]);
      expect(_tokens('dart', r"""final p = r'\'; print(true); // tail"""), [
        ('final', _keyword),
        (r"""r'\'""", _string),
        ('print', _function),
        ('true', _constant),
        ('// tail', _comment),
      ]);
      expect(_tokens('dart', "final p = r'''a\\'''; return; // tail"), [
        ('final', _keyword),
        ("r'''a\\'''", _string),
        ('return', _keyword),
        ('// tail', _comment),
      ]);
      expect(_tokens('rust', r'''let p = r"\"; return; // tail'''), [
        ('let', _keyword),
        (r'''r"\"''', _string),
        ('return', _keyword),
        ('// tail', _comment),
      ]);
      expect(_tokens('rust', r'''let p = r#"\""#; return; // tail'''), [
        ('let', _keyword),
        (r'''r#"\""#''', _string),
        ('return', _keyword),
        ('// tail', _comment),
      ]);
    });

    for (final shell in ['bash', 'sh', 'zsh', 'shell', 'console']) {
      test('a double-quoted $shell string goes on over lines', () {
        expect(_tokens(shell, 'echo "one\n# two \\" three\n" && exit # c'), [
          ('echo', _function),
          ('"one\n# two \\" three\n"', _string),
          ('exit', _keyword),
          ('# c', _comment),
        ]);
        expect(_tokens(shell, 'echo "a # b" # c\nexit'), [
          ('echo', _function),
          ('"a # b"', _string),
          ('# c', _comment),
          ('exit', _keyword),
        ]);
        expect(_tokens(shell, 'echo "open\n# not a comment\nexit'), [
          ('echo', _function),
          ('"open\n# not a comment\nexit', _string),
        ]);
        expect(_tokens(shell, 'echo a#b # c'), [
          ('echo', _function),
          ('# c', _comment),
        ]);
      });
    }

    test('a Ruby comment starts at any # outside of text', () {
      expect(_tokens('ruby', 'x = 1# return true\nreturn x'), [
        ('1', _number),
        ('# return true', _comment),
        ('return', _keyword),
      ]);
      expect(_tokens('rb', 'puts "a # b" + \'c # d\'# return\nreturn'), [
        ('puts', _function),
        ('"a # b"', _string),
        ("'c # d'", _string),
        ('# return', _comment),
        ('return', _keyword),
      ]);
    });

    test('the other languages tell their words apart', () {
      const samples = {
        'csharp': ('public class A { string s = @"x"; } // c', 'public'),
        'dart': ("final x = r'raw'; // c", 'final'),
        'go': ('func main() { s := `raw` } // c', 'func'),
        'java': ('public final class A { String s = "x"; } // c', 'final'),
        'kotlin': ('fun f(): String = """raw""" // c', 'fun'),
        'lua': ('local x = [[long]] -- c', 'local'),
        'php': (r'<?php function f($a) { return "x"; } // c', 'function'),
        'ruby': ('def run; puts "a" end # c', 'def'),
        'swift': ('func f() -> String { return "a" } // c', 'func'),
      };
      for (final MapEntry(key: language, value: (code, keyword))
          in samples.entries) {
        final tokens = _tokens(language, code);
        expect(tokens, contains((keyword, _keyword)), reason: language);
        expect(
          tokens.where((token) => token.$2 == _string),
          hasLength(1),
          reason: language,
        );
        expect(tokens.last.$2, _comment, reason: language);
      }
    });
  });
}
