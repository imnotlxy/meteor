import 'package:meteor/models/code_highlight.dart';
import 'package:meteor/services/highlight/code_grammar.dart';

const _slashComments = ['//'];
const _starComments = [('/*', '*/')];
const _doubleQuoted = QuoteRule('"');
const _singleQuoted = QuoteRule("'");
const _annotations = {0x40: CodeToken.type};

final bashGrammar = CodeGrammar(
  hasMembers: false,
  keywords:
      'if then else elif fi for while until do done case esac in function '
      'select time return break continue local export readonly declare '
      'typeset unset shift exit',
  constants: 'true false',
  builtins:
      'echo printf cd pwd read source alias eval exec set test trap wait '
      'kill ls cat grep sed awk find mkdir rm cp mv chmod chown sudo curl '
      'wget git tar ssh touch head tail sort uniq xargs',
  lineComments: const ['#'],
  commentsNeedBoundary: true,
  quotes: const [
    QuoteRule('"', multiline: true),
    QuoteRule("'", escapes: false, multiline: true),
  ],
  sigils: const {0x24: CodeToken.property},
  bracedSigils: true,
  namePartCharacters: '-',
);

const _cKeywords =
    'if else for while do switch case default break continue return goto '
    'sizeof typedef struct union enum static extern const volatile inline '
    'register restrict auto';
const _cTypes =
    'void char short int long float double signed unsigned bool size_t '
    'ssize_t int8_t int16_t int32_t int64_t uint8_t uint16_t uint32_t '
    'uint64_t intptr_t uintptr_t ptrdiff_t wchar_t FILE';

final cGrammar = CodeGrammar(
  keywords: _cKeywords,
  types: _cTypes,
  constants: 'NULL true false',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [_doubleQuoted],
  quotePrefixes: const {'l', 'u', 'u8'},
  hasCharacterLiterals: true,
  hasPreprocessor: true,
);

final cppGrammar = CodeGrammar(
  keywords:
      '$_cKeywords class namespace template typename public private '
      'protected virtual override final friend operator new delete this '
      'throw try catch using constexpr consteval constinit decltype explicit '
      'mutable noexcept static_cast dynamic_cast const_cast reinterpret_cast '
      'concept requires co_await co_return co_yield export import module '
      'static_assert thread_local alignas alignof and or not xor',
  types: '$_cTypes char8_t char16_t char32_t string vector map set',
  constants: 'NULL nullptr true false',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [_doubleQuoted],
  quotePrefixes: const {'l', 'u', 'u8', 'r', 'lr', 'ur', 'u8r'},
  hasCharacterLiterals: true,
  hasPreprocessor: true,
);

final csharpGrammar = CodeGrammar(
  keywords:
      'abstract as async await base break case catch checked class const '
      'continue default delegate do else enum event explicit extern finally '
      'fixed for foreach get goto if implicit in init interface internal is '
      'lock namespace new operator out override params partial private '
      'protected public readonly record ref required return sealed set '
      'sizeof stackalloc static struct switch this throw try typeof unchecked '
      'unsafe using var virtual volatile when where while with yield',
  types:
      'bool byte char decimal double dynamic float int long nint nuint '
      'object sbyte short string uint ulong ushort void',
  constants: 'true false null',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [
    QuoteRule('"""', multiline: true, escapes: false),
    QuoteRule(r'$@"', close: '"', escapes: false, multiline: true),
    QuoteRule(r'@$"', close: '"', escapes: false, multiline: true),
    QuoteRule('@"', close: '"', escapes: false, multiline: true),
    QuoteRule(r'$"', close: '"'),
    _doubleQuoted,
  ],
  hasCharacterLiterals: true,
  hasPreprocessor: true,
  capitalizedTypes: true,
);

final dartGrammar = CodeGrammar(
  keywords:
      'abstract as assert async await base break case catch class const '
      'continue covariant default deferred do else enum export extends '
      'extension external factory final finally for get hide if implements '
      'import in interface is late library mixin new of on operator part '
      'required rethrow return sealed set show static super switch sync this '
      'throw try typedef var when while with yield',
  types: 'void dynamic int double num bool',
  constants: 'true false null',
  lineComments: _slashComments,
  blockComments: _starComments,
  nestsBlockComments: true,
  quotes: const [
    QuoteRule('"""', multiline: true),
    QuoteRule("'''", multiline: true),
    _doubleQuoted,
    _singleQuoted,
  ],
  quotePrefixes: const {'r'},
  capitalizedTypes: true,
  sigils: _annotations,
  nameStartCharacters: r'$',
);

final goGrammar = CodeGrammar(
  keywords:
      'break case chan const continue default defer else fallthrough for '
      'func go goto if import interface map package range return select '
      'struct switch type var',
  types:
      'any bool byte complex64 complex128 error float32 float64 int int8 '
      'int16 int32 int64 rune string uint uint8 uint16 uint32 uint64 uintptr',
  constants: 'true false nil iota',
  builtins:
      'append cap clear close complex copy delete imag len make max min new '
      'panic print println real recover',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [
    _doubleQuoted,
    QuoteRule('`', escapes: false, multiline: true),
  ],
  hasCharacterLiterals: true,
);

final javaGrammar = CodeGrammar(
  keywords:
      'abstract assert break case catch class continue default do else enum '
      'extends final finally for goto if implements import instanceof '
      'interface native new package permits private protected '
      'public record return sealed static strictfp super switch synchronized '
      'this throw throws transient try var volatile while yield',
  types: 'boolean byte char double float int long short void',
  constants: 'true false null',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [QuoteRule('"""', multiline: true), _doubleQuoted],
  hasCharacterLiterals: true,
  capitalizedTypes: true,
  sigils: _annotations,
  nameStartCharacters: r'$',
);

const _javascriptKeywords =
    'async await break case catch class const continue debugger default '
    'delete do else export extends finally for from function get if import '
    'in instanceof let new of return set static super switch this throw try '
    'typeof var void while with yield';
const _javascriptQuotes = [
  _doubleQuoted,
  _singleQuoted,
  QuoteRule('`', multiline: true),
];

final javascriptGrammar = CodeGrammar(
  keywords: _javascriptKeywords,
  constants: 'true false null undefined NaN Infinity',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: _javascriptQuotes,
  capitalizedTypes: true,
  nameStartCharacters: r'$',
);

final typescriptGrammar = CodeGrammar(
  keywords:
      '$_javascriptKeywords abstract as asserts declare enum implements '
      'infer interface is keyof module namespace override private protected '
      'public readonly satisfies type unique',
  types: 'any bigint boolean never number object string symbol unknown',
  constants: 'true false null undefined NaN Infinity',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: _javascriptQuotes,
  capitalizedTypes: true,
  sigils: _annotations,
  nameStartCharacters: r'$',
);

final jsonGrammar = CodeGrammar(
  constants: 'true false null',
  lineComments: _slashComments,
  blockComments: _starComments,
  quotes: const [_doubleQuoted],
  keyStrings: true,
);

final kotlinGrammar = CodeGrammar(
  keywords:
      'abstract actual annotation as break by catch class companion const '
      'constructor continue crossinline data do else enum expect external '
      'final finally for fun get if import in infix init inline inner '
      'interface internal is lateinit noinline object open operator out '
      'override package private protected public reified return sealed set '
      'super suspend tailrec this throw try typealias val value var vararg '
      'when where while',
  constants: 'true false null',
  lineComments: _slashComments,
  blockComments: _starComments,
  nestsBlockComments: true,
  quotes: const [
    QuoteRule('"""', multiline: true, escapes: false),
    _doubleQuoted,
  ],
  hasCharacterLiterals: true,
  capitalizedTypes: true,
  sigils: _annotations,
);

final luaGrammar = CodeGrammar(
  keywords:
      'and break do else elseif end for function goto if in local not or '
      'repeat return then until while',
  constants: 'true false nil',
  builtins:
      'assert error getmetatable ipairs next pairs pcall print rawequal '
      'rawget rawset require select setmetatable tonumber tostring type '
      'unpack xpcall',
  lineComments: const ['--'],
  blockComments: const [('--[[', ']]')],
  quotes: const [
    _doubleQuoted,
    _singleQuoted,
    QuoteRule('[[', close: ']]', escapes: false, multiline: true),
  ],
);

final phpGrammar = CodeGrammar(
  keywords:
      'abstract and as break callable case catch class clone const continue '
      'declare default do echo else elseif empty enddeclare endfor '
      'endforeach endif endswitch endwhile enum extends final finally fn for '
      'foreach function global goto if implements include include_once '
      'instanceof insteadof interface isset list match namespace new or '
      'print private protected public readonly require require_once return '
      'static switch throw trait try unset use var while xor yield',
  types:
      'array bool float int iterable mixed never object string void self '
      'parent',
  constants: 'true false null TRUE FALSE NULL',
  lineComments: const ['//', '#'],
  blockComments: _starComments,
  quotes: const [
    QuoteRule('"', multiline: true),
    QuoteRule("'", multiline: true),
  ],
  capitalizedTypes: true,
  sigils: const {0x24: CodeToken.property},
);

final pythonGrammar = CodeGrammar(
  keywords:
      'and as assert async await break case class continue def del elif '
      'else except finally for from global if import in is lambda match '
      'nonlocal not or pass raise return try while with yield',
  types: 'int float str bool bytes list dict set tuple object complex',
  constants: 'True False None self cls',
  builtins:
      'abs all any enumerate filter getattr hasattr isinstance issubclass '
      'iter len map max min next open print range repr reversed round '
      'setattr sorted sum super type zip',
  lineComments: const ['#'],
  quotes: const [
    QuoteRule('"""', multiline: true),
    QuoteRule("'''", multiline: true),
    _doubleQuoted,
    _singleQuoted,
  ],
  quotePrefixes: const {'r', 'b', 'f', 'u', 'rb', 'br', 'fr', 'rf'},
  rawTextEscapesQuotes: true,
  capitalizedTypes: true,
  sigils: const {0x40: CodeToken.function},
);

final rubyGrammar = CodeGrammar(
  keywords:
      'alias and begin break case class def defined? do else elsif end '
      'ensure for if in module next not or redo rescue retry return super '
      'then undef unless until when while yield require require_relative '
      'include extend attr_reader attr_writer attr_accessor private public '
      'protected raise',
  constants: 'true false nil self',
  builtins: 'puts print p gets format lambda proc loop',
  lineComments: const ['#'],
  quotes: const [
    QuoteRule('"', multiline: true),
    QuoteRule("'", multiline: true),
    QuoteRule('`'),
  ],
  capitalizedTypes: true,
  sigils: const {
    0x40: CodeToken.property,
    0x24: CodeToken.property,
    0x3a: CodeToken.constant,
  },
  namePartCharacters: '?!',
);

final rustGrammar = CodeGrammar(
  keywords:
      'as async await break const continue crate dyn else enum extern fn for '
      'if impl in let loop match mod move mut pub ref return self static '
      'struct super trait type union unsafe use where while',
  types:
      'bool char f32 f64 i8 i16 i32 i64 i128 isize str u8 u16 u32 u64 u128 '
      'usize Self',
  constants: 'true false',
  lineComments: _slashComments,
  blockComments: _starComments,
  nestsBlockComments: true,
  quotes: const [QuoteRule('"', multiline: true)],
  quotePrefixes: const {'r', 'b', 'br', 'c', 'cr'},
  hasCharacterLiterals: true,
  hasLifetimes: true,
  hasHashedRawStrings: true,
  hasMacros: true,
  capitalizedTypes: true,
);

final sqlGrammar = CodeGrammar(
  keywords:
      'add all alter and as asc begin between by cascade case check column '
      'commit constraint create cross database default delete desc distinct '
      'drop else end except exists foreign from full group having if in '
      'index inner insert intersect into is join key left like limit not '
      'offset on or order outer primary references returning right rollback '
      'select set table then transaction trigger truncate union unique '
      'update using values view when where with',
  types:
      'bigint binary blob boolean char date datetime decimal double float '
      'int integer interval json jsonb numeric real serial smallint text '
      'time timestamp uuid varchar',
  constants: 'true false null',
  ignoresCase: true,
  lineComments: const ['--'],
  blockComments: _starComments,
  quotes: const [
    QuoteRule("'", escapes: false, multiline: true),
    QuoteRule('"', escapes: false),
    QuoteRule('`', escapes: false),
  ],
);

final swiftGrammar = CodeGrammar(
  keywords:
      'actor any as associatedtype async await break case catch class '
      'continue convenience default defer deinit do dynamic else enum '
      'extension fallthrough fileprivate final for func get guard if import '
      'in indirect infix init inout internal is lazy let mutating '
      'nonisolated nonmutating open operator optional override postfix '
      'prefix private protocol public repeat required rethrows return set '
      'some static struct subscript super switch throw throws try typealias '
      'unowned var weak where while willSet didSet',
  constants: 'true false nil self',
  lineComments: _slashComments,
  blockComments: _starComments,
  nestsBlockComments: true,
  quotes: const [QuoteRule('"""', multiline: true), _doubleQuoted],
  hasPreprocessor: true,
  capitalizedTypes: true,
  sigils: _annotations,
);
