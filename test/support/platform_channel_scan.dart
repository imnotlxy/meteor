/// Finds the platform channels Meteor's Dart code opens and the ones its
/// runners and plugins register, per build target, by reading the sources:
/// only real channel constructions count, comments do not, and a name that
/// is neither a string literal nor a constant of the same file is an error
/// rather than something skipped.
library;

import 'dart:io';

/// A build the native side is compiled for. [macosPerf] is the macOS build
/// with `METEOR_PERF` that tool/perf uses.
enum Target { android, ios, macos, macosPerf, linux, windows }

/// The source could not be read the way the scan needs to.
class ChannelScanException implements Exception {
  final String message;

  ChannelScanException(this.message);

  @override
  String toString() => 'ChannelScanException: $message';
}

/// The channel names of one package (the app or a plugin), on both sides.
class PackageChannels {
  final Set<String> dart;
  final Map<Target, Set<String>> native;

  PackageChannels(this.dart, this.native);

  Set<String> nativeOn(Target target) => native[target] ?? const {};
}

/// Reads the package at [root]; [overrides] replaces the contents of files
/// by their path relative to the repository, so tests can scan a variant
/// of the real sources.
PackageChannels scanPackage(
  String root, {
  Map<String, String> overrides = const {},
}) {
  String read(File file) {
    final path = _relative(file.path);
    return overrides[path] ?? file.readAsStringSync();
  }

  final dart = <String>{};
  for (final dir in ['lib', if (root == '.') 'tool']) {
    for (final file in _sources(Directory('$root/$dir'))) {
      if (file.path.endsWith('.dart')) {
        dart.addAll(channelNamesIn(read(file), Language.dart, file.path));
      }
    }
  }

  final native = <Target, Set<String>>{};
  for (final MapEntry(key: dir, value: targets) in _nativeTargets.entries) {
    for (final file in _sources(Directory('$root/$dir'))) {
      final language = _languageOf(file.path);
      if (language == null) {
        _checkObjectiveC(file, read);
        continue;
      }
      final source = read(file);
      for (final target in targets) {
        final active = language == Language.swift
            ? activeSwift(source, target, file.path)
            : language == Language.c
            ? checkedC(source, file.path)
            : source;
        native
            .putIfAbsent(target, () => {})
            .addAll(channelNamesIn(active, language, file.path));
      }
    }
  }
  return PackageChannels(dart, native);
}

enum Language { dart, kotlin, swift, c }

const _nativeTargets = {
  'android': [Target.android],
  'ios': [Target.ios],
  'macos': [Target.macos, Target.macosPerf],
  'darwin': [Target.ios, Target.macos, Target.macosPerf],
  'linux': [Target.linux],
  'windows': [Target.windows],
};

const _generatedDirectories = {
  'build',
  'ephemeral',
  'flutter',
  'Flutter',
  '.dart_tool',
  '.gradle',
  '.cxx',
  '.symlinks',
  'Pods',
};

Iterable<File> _sources(Directory root) {
  if (!root.existsSync()) return const [];
  return root
      .listSync(recursive: true, followLinks: false)
      .whereType<File>()
      .where(
        (file) => !file.uri.pathSegments.any(_generatedDirectories.contains),
      );
}

String _relative(String path) =>
    path.startsWith('./') ? path.substring(2) : path;

Language? _languageOf(String path) {
  if (path.endsWith('.kt') || path.endsWith('.java')) return Language.kotlin;
  if (path.endsWith('.swift')) return Language.swift;
  for (final extension in ['.c', '.cc', '.cpp', '.h']) {
    if (path.endsWith(extension)) return Language.c;
  }
  return null;
}

/// Objective-C is not read for names, so a channel created there fails the
/// scan instead of going unseen; GeneratedPluginRegistrant.m creates none.
void _checkObjectiveC(File file, String Function(File) read) {
  if (!file.path.endsWith('.m') && !file.path.endsWith('.mm')) return;
  if (_objectiveCStyle.hasMatch(stripComments(read(file)))) {
    throw ChannelScanException(
      '${file.path}: Objective-C channels are not scanned',
    );
  }
}

/// [source] with comments blanked out, keeping string literals and line
/// breaks where they were.
String stripComments(String source) {
  final out = StringBuffer();
  var i = 0;
  while (i < source.length) {
    if (source.startsWith('//', i)) {
      while (i < source.length && source[i] != '\n') {
        i++;
      }
    } else if (source.startsWith('/*', i)) {
      var depth = 0;
      do {
        if (source.startsWith('/*', i)) {
          depth++;
          i += 2;
        } else if (source.startsWith('*/', i)) {
          depth--;
          i += 2;
        } else {
          if (source[i] == '\n') out.write('\n');
          i++;
        }
      } while (depth > 0 && i < source.length);
    } else if (source[i] == '"' || source[i] == "'") {
      final end = _stringEnd(source, i);
      out.write(source.substring(i, end));
      i = end;
    } else {
      out.write(source[i]);
      i++;
    }
  }
  return out.toString();
}

int _stringEnd(String source, int start) {
  final quote = source[start];
  final triple = '$quote$quote$quote';
  if (source.startsWith(triple, start)) {
    final end = source.indexOf(triple, start + 3);
    return end < 0 ? source.length : end + 3;
  }
  var i = start + 1;
  while (i < source.length && source[i] != quote && source[i] != '\n') {
    i += source[i] == r'\' ? 2 : 1;
  }
  return i + 1;
}

final _constructions = {
  Language.dart: RegExp(r'\b(?:Method|Event|BasicMessage)Channel\s*\('),
  Language.kotlin: RegExp(r'\b(?:Method|Event|BasicMessage)Channel\s*\('),
  Language.swift: RegExp(r'\bFlutter(?:Method|Event|BasicMessage)Channel\s*\('),
  Language.c: RegExp(
    r'\b(?:(?:Method|Event|BasicMessage)Channel<[^();{}]*>|'
    r'fl_(?:method|event|basic_message)_channel_new)\s*\(',
  ),
};

final _objectiveCStyle = RegExp(r'\bFlutter\w*Channel\b');

/// The names of the channels [source] constructs, read from the name
/// argument of each construction.
Set<String> channelNamesIn(String source, Language language, String path) {
  final code = stripComments(source);
  return {
    for (final match in _constructions[language]!.allMatches(code))
      _resolve(
        _nameArgument(_arguments(code, match.end - 1), language, path),
        code,
        path,
      ),
  };
}

List<String> _arguments(String code, int open) {
  final arguments = <String>[];
  var depth = 0;
  var start = open + 1;
  var i = open;
  while (i < code.length) {
    final char = code[i];
    if (char == '"' || char == "'") {
      i = _stringEnd(code, i);
      continue;
    }
    if ('([{'.contains(char)) depth++;
    if (')]}'.contains(char)) {
      depth--;
      if (depth == 0) {
        arguments.add(code.substring(start, i).trim());
        return arguments;
      }
    }
    if (char == ',' && depth == 1) {
      arguments.add(code.substring(start, i).trim());
      start = i + 1;
    }
    i++;
  }
  throw StateError('unbalanced parentheses');
}

String _nameArgument(List<String> arguments, Language language, String path) {
  switch (language) {
    case Language.dart:
      return arguments.first;
    case Language.swift:
      for (final argument in arguments) {
        if (argument.startsWith('name:')) {
          return argument.substring('name:'.length).trim();
        }
      }
      throw ChannelScanException('$path: channel without a name: argument');
    case Language.kotlin || Language.c:
      if (arguments.length < 2) {
        throw ChannelScanException('$path: channel without a name argument');
      }
      return arguments[1];
  }
}

final _literal = RegExp(r'''^(?:"([^"\\$]*)"|'([^'\\$]*)')$''');
final _identifier = RegExp(r'^[A-Za-z_]\w*$');

String _resolve(String expression, String code, String path) {
  final literal = _literal.firstMatch(expression);
  if (literal != null) return literal.group(1) ?? literal.group(2)!;
  if (_identifier.hasMatch(expression)) {
    final declarations = RegExp(
      r'(?:\bconst\s+val|\bval|\blet|\bvar|\bconst|\bfinal|\bconstexpr\s+char|'
      r'\bconst\s+char)\s+(?:String\s+)?'
      '$expression'
      r'''(?:\[\])?(?:\s*:\s*String)?\s*=\s*(r?"[^"\\]*"|r?'[^'\\]*')\s*;?''',
    ).allMatches(code).toList();
    if (declarations.length == 1) {
      return _resolve(declarations.single.group(1)!, code, path);
    }
  }
  throw ChannelScanException(
    '$path: cannot tell which channel `$expression` names',
  );
}

final _directive = RegExp(r'^\s*#\s*(if|elseif|else|endif)\b(.*)$');

/// The Swift code compiled for [target], with lines in inactive `#if`
/// branches blanked out.
String activeSwift(String source, Target target, String path) {
  final lines = stripComments(source).split('\n');
  // Each frame: whether the enclosing code is active, whether a branch of
  // this #if was taken, and whether the current branch is active.
  final stack = <({bool outer, bool taken, bool active})>[];
  bool active() => stack.isEmpty || stack.last.active;
  final out = <String>[];
  for (final line in lines) {
    final directive = _directive.firstMatch(line);
    if (directive == null) {
      out.add(active() ? line : '');
      continue;
    }
    final condition = directive.group(2)!.trim();
    switch (directive.group(1)) {
      case 'if':
        final outer = active();
        final value = outer && _swiftCondition(condition, target, path);
        stack.add((outer: outer, taken: value, active: value));
      case 'elseif':
        final frame = stack.removeLast();
        final value =
            frame.outer &&
            !frame.taken &&
            _swiftCondition(condition, target, path);
        stack.add((
          outer: frame.outer,
          taken: frame.taken || value,
          active: value,
        ));
      case 'else':
        final frame = stack.removeLast();
        stack.add((
          outer: frame.outer,
          taken: true,
          active: frame.outer && !frame.taken,
        ));
      case 'endif':
        stack.removeLast();
    }
    out.add('');
  }
  return out.join('\n');
}

bool _swiftCondition(String condition, Target target, String path) {
  final tokens = RegExp(r'\s*(os\(\w+\)|[A-Za-z_]\w*|&&|\|\||!|\(|\))')
      .allMatches(condition)
      .map((match) => match.group(1)!)
      .toList();
  if (tokens.join().replaceAll(' ', '') != condition.replaceAll(' ', '')) {
    throw ChannelScanException('$path: cannot evaluate #if $condition');
  }
  var position = 0;
  late final bool Function() or;

  bool atom() {
    final token = tokens[position++];
    switch (token) {
      case '!':
        return !atom();
      case '(':
        final value = or();
        position++;
        return value;
      case 'os(iOS)':
        return target == Target.ios;
      case 'os(macOS)':
        return target == Target.macos || target == Target.macosPerf;
      case 'METEOR_PERF':
        return target == Target.macosPerf;
      default:
        throw ChannelScanException('$path: unknown #if condition $token');
    }
  }

  bool and() {
    var value = atom();
    while (position < tokens.length && tokens[position] == '&&') {
      position++;
      value = atom() && value;
    }
    return value;
  }

  or = () {
    var value = and();
    while (position < tokens.length && tokens[position] == '||') {
      position++;
      value = and() || value;
    }
    return value;
  };

  return or();
}

final _cDirective = RegExp(r'^\s*#\s*(if|ifdef|ifndef|elif|else|endif)\b(.*)$');

/// [source] unchanged, after making sure no channel is constructed inside a
/// conditional other than a header's include guard, which the scan cannot
/// tell the outcome of.
String checkedC(String source, String path) {
  final lines = stripComments(source).split('\n');
  final guards = <bool>[];
  for (final line in lines) {
    final directive = _cDirective.firstMatch(line);
    if (directive != null) {
      switch (directive.group(1)) {
        case 'if' || 'ifdef' || 'ifndef':
          final isGuard =
              directive.group(1) == 'ifndef' &&
              directive.group(2)!.trim().endsWith('_H_');
          guards.add(isGuard);
        case 'endif':
          guards.removeLast();
        default:
          guards[guards.length - 1] = false;
      }
      continue;
    }
    if (guards.any((isGuard) => !isGuard) &&
        _constructions[Language.c]!.hasMatch(line)) {
      throw ChannelScanException('$path: channel inside a conditional: $line');
    }
  }
  return source;
}
