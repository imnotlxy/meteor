import 'package:meteor/services/highlight/code_grammar.dart';
import 'package:meteor/services/highlight/code_grammars.dart';
import 'package:meteor/services/highlight/code_scanner.dart';
import 'package:meteor/services/highlight/config_lexers.dart';
import 'package:meteor/services/highlight/diff_lexer.dart';
import 'package:meteor/services/highlight/markdown_lexer.dart';
import 'package:meteor/services/highlight/markup_lexer.dart';
import 'package:meteor/services/highlight/style_lexer.dart';

/// Code longer than this many UTF-16 code units is not highlighted, as in
/// Element Web.
const int maximumHighlightedCodeLength = 4096;

/// A language whose code can be highlighted.
///
/// Every language is read by a lexer that goes over the code once, without
/// going back, so highlighting takes time in proportion to the length of the
/// code whatever the code is. That makes it cheap enough to do where a
/// message is parsed, with nothing to wait for.
class CodeLanguage {
  CodeLanguage._(this.name, this._scan, [this.aliases = const []]);

  CodeLanguage._grammar(
    String name,
    CodeGrammar grammar, [
    List<String>? aliases,
  ]) : this._(
         name,
         (scanner) => scanGrammar(scanner, grammar),
         aliases ?? const [],
       );

  /// The name highlight.js 11 knows the language by.
  final String name;

  /// The other names highlight.js 11 knows it by.
  final List<String> aliases;

  final void Function(CodeScanner scanner) _scan;

  static final List<CodeLanguage> values = List.unmodifiable([
    CodeLanguage._grammar('bash', bashGrammar, ['sh', 'zsh']),
    CodeLanguage._grammar('shell', bashGrammar, ['console', 'shellsession']),
    CodeLanguage._grammar('c', cGrammar, ['h']),
    CodeLanguage._grammar('cpp', cppGrammar, [
      'cc',
      'c++',
      'h++',
      'hpp',
      'hh',
      'hxx',
      'cxx',
    ]),
    CodeLanguage._grammar('csharp', csharpGrammar, ['cs', 'c#']),
    CodeLanguage._('css', scanStyle),
    CodeLanguage._grammar('dart', dartGrammar),
    CodeLanguage._('diff', scanDiff, ['patch']),
    CodeLanguage._grammar('go', goGrammar, ['golang']),
    CodeLanguage._('xml', scanMarkup, [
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
    ]),
    CodeLanguage._grammar('java', javaGrammar, ['jsp']),
    CodeLanguage._grammar('javascript', javascriptGrammar, [
      'js',
      'jsx',
      'mjs',
      'cjs',
    ]),
    CodeLanguage._grammar('json', jsonGrammar, ['jsonc']),
    CodeLanguage._grammar('kotlin', kotlinGrammar, ['kt', 'kts']),
    CodeLanguage._grammar('lua', luaGrammar),
    CodeLanguage._('markdown', scanMarkdown, ['md', 'mkdown', 'mkd']),
    CodeLanguage._grammar('php', phpGrammar),
    CodeLanguage._grammar('python', pythonGrammar, ['py', 'gyp', 'ipython']),
    CodeLanguage._grammar('ruby', rubyGrammar, [
      'rb',
      'gemspec',
      'podspec',
      'thor',
      'irb',
    ]),
    CodeLanguage._grammar('rust', rustGrammar, ['rs']),
    CodeLanguage._grammar('sql', sqlGrammar),
    CodeLanguage._grammar('swift', swiftGrammar),
    CodeLanguage._('ini', scanToml, ['toml']),
    CodeLanguage._grammar('typescript', typescriptGrammar, [
      'ts',
      'tsx',
      'mts',
      'cts',
    ]),
    CodeLanguage._('yaml', scanYaml, ['yml']),
  ]);

  static final Map<String, CodeLanguage> _byName = {
    for (final language in values) ...{
      language.name: language,
      for (final alias in language.aliases) alias: language,
    },
  };

  /// The language that [name] is a name or an alias of, in whatever case.
  static CodeLanguage? named(String name) => _byName[name.toLowerCase()];

  /// The tokens of [code] as `start, end, token` for each, in the order of
  /// the code, with offsets in UTF-16 code units and the index of a
  /// `CodeToken`. Null for code too long to highlight.
  List<int>? highlight(String code) {
    if (code.length > maximumHighlightedCodeLength) {
      return null;
    }
    return scan(code).runs;
  }

  /// Reads all of [code], however long, and returns what read it.
  CodeScanner scan(String code) {
    final scanner = CodeScanner(code);
    _scan(scanner);
    return scanner;
  }
}
