/// Finds what the Dart side of the FFI asks of Rust by reading its syntax
/// tree: every command it issues, and every event it listens for. Whatever
/// isn't spelled out where it is used can't be told from here and is listed
/// as unresolved, so that nothing goes missing without a word.
library;

import 'dart:collection';
import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:analyzer/dart/ast/visitor.dart';

/// The names read off the sources, each sorted.
class DartSurface {
  final commands = SplayTreeSet<String>();
  final events = SplayTreeSet<String>();

  /// Where a name is computed or a helper is passed around, as
  /// `<path>: <code>`.
  final unresolved = SplayTreeSet<String>();
}

/// Every Dart source below `lib`, by its path from the repository's root.
Map<String, String> libSources() => {
  for (final file in Directory('lib').listSync(recursive: true))
    if (file is File && file.path.endsWith('.dart'))
      file.path: file.readAsStringSync(),
};

DartSurface scanDartSurface(Map<String, String> sources) {
  final index = _Index();
  sources.forEach((path, code) {
    final parsed = parseString(content: code, path: path);
    parsed.unit.accept(_Indexer(index, path));
  });
  final surface = DartSurface();
  final commands = _NameTrail(index, surface.commands, surface.unresolved);
  for (final call in index.commandCalls) {
    commands.follow(call.path, _positional(call.node, 0), at: call.node);
  }
  final trail = _NameTrail(index, surface.events, surface.unresolved);
  index.eventStreams.forEach(trail.followEventStream);
  return surface;
}

class _Located<T extends AstNode> {
  const _Located(this.path, this.node);

  final String path;
  final T node;
}

class _Index {
  final commandCalls = <_Located<MethodInvocation>>[];
  final eventStreams = <_Located<Expression>>[];
  final calls = <String, List<_Located<MethodInvocation>>>{};
  final references = <String, List<_Located<SimpleIdentifier>>>{};
  final sets = <String, Expression>{};
}

Expression? _positional(MethodInvocation call, int position) {
  final arguments = call.argumentList.arguments;
  if (position >= arguments.length) {
    return null;
  }
  final argument = arguments[position];
  return argument is NamedArgument ? null : argument.argumentExpression;
}

/// A private name means another thing in each file.
String _keyOf(String path, String name) =>
    name.startsWith('_') ? '$path|$name' : name;

class _Indexer extends RecursiveAstVisitor<void> {
  _Indexer(this.index, this.path);

  final _Index index;
  final String path;
  final _aliases = <String>{};

  static bool _isNative(Expression? node) =>
      node?.toSource() == 'MeteorNative.instance';

  @override
  void visitVariableDeclaration(VariableDeclaration node) {
    final value = node.initializer;
    if (value != null) {
      index.sets[node.name.lexeme] = value;
    }
    if (_isNative(value)) {
      _aliases.add(node.name.lexeme);
    }
    super.visitVariableDeclaration(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final name = node.methodName.name;
    final target = node.realTarget;
    final isOfNative =
        _isNative(target) ||
        (target is SimpleIdentifier && _aliases.contains(target.name));
    if ((name == 'command' || name == 'reachableCommand') && isOfNative) {
      index.commandCalls.add(_Located(path, node));
    }
    index.calls
        .putIfAbsent(_keyOf(path, name), () => [])
        .add(_Located(path, node));
    super.visitMethodInvocation(node);
  }

  @override
  void visitPropertyAccess(PropertyAccess node) {
    if (node.propertyName.name == 'events' && _isNative(node.realTarget)) {
      index.eventStreams.add(_Located(path, node));
    }
    super.visitPropertyAccess(node);
  }

  @override
  void visitPrefixedIdentifier(PrefixedIdentifier node) {
    if (node.identifier.name == 'events' &&
        _aliases.contains(node.prefix.name)) {
      index.eventStreams.add(_Located(path, node));
    }
    super.visitPrefixedIdentifier(node);
  }

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    final parent = node.parent;
    final isCalled = parent is MethodInvocation && parent.methodName == node;
    if (!isCalled) {
      index.references
          .putIfAbsent(_keyOf(path, node.name), () => [])
          .add(_Located(path, node));
    }
    super.visitSimpleIdentifier(node);
  }
}

/// Follows a name back to where it is spelled out, through the helpers that
/// hand it on.
class _NameTrail {
  _NameTrail(this.index, this.names, this.unresolved);

  final _Index index;
  final Set<String> names;
  final Set<String> unresolved;
  final _helpers = <String, int>{};

  void followEventStream(_Located<Expression> stream) {
    final filter = stream.node.parent;
    final closure =
        filter is MethodInvocation && filter.methodName.name == 'where'
        ? _positional(filter, 0)
        : null;
    if (closure is! FunctionExpression) {
      _report(stream.path, filter ?? stream.node);
      return;
    }
    final parameter = closure.parameters?.parameters.singleOrNull?.name?.lexeme;
    final tests = _EventNameTests('$parameter.name');
    closure.body.accept(tests);
    if (tests.compared.isEmpty && tests.lookedUpIn.isEmpty) {
      _report(stream.path, closure);
    }
    for (final name in tests.compared) {
      follow(stream.path, name, at: name);
    }
    for (final set in tests.lookedUpIn) {
      _followSet(stream.path, set);
    }
  }

  void _followSet(String path, Expression set) {
    final field = switch (set) {
      PrefixedIdentifier(:final identifier) => identifier.name,
      SimpleIdentifier(:final name) => name,
      _ => null,
    };
    final declared = index.sets[field];
    if (declared is! SetOrMapLiteral) {
      _report(path, set);
      return;
    }
    for (final element in declared.elements) {
      follow(path, element is Expression ? element : null, at: set);
    }
  }

  void follow(String path, Expression? use, {required AstNode at}) {
    if (use is StringLiteral && use.stringValue != null) {
      names.add(use.stringValue!);
      return;
    }
    final place = use == null ? null : _parameterHolding(use);
    if (place == null) {
      _report(path, use ?? at);
      return;
    }
    final (helper, position) = place;
    final key = _keyOf(path, helper);
    if (_helpers.containsKey(key)) {
      return;
    }
    _helpers[key] = position;
    for (final call
        in index.calls[key] ?? const <_Located<MethodInvocation>>[]) {
      follow(call.path, _positional(call.node, position), at: call.node);
    }
    for (final reference in index.references[key] ?? const []) {
      _report(reference.path, reference.node.parent ?? reference.node);
    }
  }

  void _report(String path, AstNode node) =>
      unresolved.add('$path: ${node.toSource()}');

  /// The named function `use` is a positional parameter of, and its place.
  (String, int)? _parameterHolding(Expression use) {
    if (use is! SimpleIdentifier) {
      return null;
    }
    for (AstNode? node = use; node != null; node = node.parent) {
      final (name, parameters) = switch (node) {
        MethodDeclaration() => (node.name.lexeme, node.parameters),
        FunctionDeclaration() => (
          node.name.lexeme,
          node.functionExpression.parameters,
        ),
        FunctionExpression() when node.parent is! FunctionDeclaration => (
          null,
          node.parameters,
        ),
        _ => (null, null),
      };
      final position = parameters?.parameters.indexWhere(
        (parameter) => parameter.name?.lexeme == use.name,
      );
      if (position != null && position >= 0) {
        final isPositional = parameters!.parameters[position].isPositional;
        return name != null && isPositional ? (name, position) : null;
      }
    }
    return null;
  }
}

/// What a `where` over the events compares `event.name` to.
class _EventNameTests extends RecursiveAstVisitor<void> {
  _EventNameTests(this.nameOfEvent);

  final String nameOfEvent;
  final compared = <Expression>[];
  final lookedUpIn = <Expression>[];

  @override
  void visitBinaryExpression(BinaryExpression node) {
    if (node.operator.lexeme == '==' &&
        node.leftOperand.toSource() == nameOfEvent) {
      compared.add(node.rightOperand);
    }
    super.visitBinaryExpression(node);
  }

  @override
  void visitMethodInvocation(MethodInvocation node) {
    final target = node.realTarget;
    if (node.methodName.name == 'contains' &&
        _positional(node, 0)?.toSource() == nameOfEvent &&
        target != null) {
      lookedUpIn.add(target);
    }
    super.visitMethodInvocation(node);
  }
}
