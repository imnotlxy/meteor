/// Keeps `native/hub/src/ffi/dart_surface.json`, which the Rust tests hold the
/// commands and events they answer to against, equal to what `lib` asks for.
/// `UPDATE_DART_SURFACE=1 flutter test test/services/native/dart_surface_test.dart`
/// writes it anew.
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'dart_surface.dart';

const _manifestPath = 'native/hub/src/ffi/dart_surface.json';

const _prelude = r'''
abstract class Commands {
  Future<Result> _run(String name, [Map args = const {}]) =>
      MeteorNative.instance.command(name, args);
  Future<void> _call(String name, [Map args = const {}]) => _run(name, args);
  Future<T> _decode<T>(String name, T Function(Object?) decode) async =>
      decode(await _run(name));
''';

const _eventPrelude = r'''
const lifecycle = {'first_kind', "second_kind"};
abstract class Streams {
  Stream<T> _on<T>(String name) =>
      MeteorNative.instance.events.where((event) => event.name == name);
''';

DartSurface _scan(String code) => scanDartSurface({'hub.dart': code});

DartSurface _commands(String body) => _scan('$_prelude $body }');

DartSurface _events(String body) => _scan('$_eventPrelude $body }');

void main() {
  group('the scan', () {
    test('finds a command however it is quoted', () {
      final surface = _commands(r'''
        Future<void> single() => _call('single');
        Future<void> double() => _call("double");
        Future<void> raw() => _call(r'raw');
        Future<void> adjacent() => _call('adj' 'acent');
      ''');
      expect(surface.commands, ['adjacent', 'double', 'raw', 'single']);
      expect(surface.unresolved, isEmpty);
    });

    test('finds a command through every helper that hands it on', () {
      final surface = _commands(r'''
        Future<int> count() => _decode('count', (value) => 1);
        Future<void> direct() => _run('direct');
        Future<void> other() => other.that._call('of_another');
      ''');
      expect(surface.commands, ['count', 'direct', 'of_another']);
    });

    test('finds a command issued outside of the helpers', () {
      final surface = _scan('''
        void elsewhere() => MeteorNative.instance.command("elsewhere", {});
        void aliased() {
          final native = MeteorNative.instance;
          native.command('aliased', {});
        }
      ''');
      expect(surface.commands, ['aliased', 'elsewhere']);
    });

    test('takes a private helper of another file for another helper', () {
      final surface = scanDartSurface({
        'hub.dart': '$_prelude }',
        'other.dart': "void other() => _call('not_a_command');",
      });
      expect(surface.commands, isEmpty);
    });

    for (final (what, code) in const [
      ('a constant', "static const n = 'x'; Future<void> f() => _call(n);"),
      ('an interpolation', r"Future<void> f(String x) async => _call('a_$x');"),
      ('a local', "Future<void> f() { final n = 'x'; return _call(n); }"),
      ('a condition', "Future<void> f(bool b) => _call(b ? 'x' : 'y');"),
      ('a named parameter', 'Future<void> f({String? n}) => _call(n!);'),
      ('a closure parameter', 'void f(List l) => l.forEach((n) => _call(n));'),
      ('a helper passed around', "void f(List l) => l.forEach(_call);"),
    ]) {
      test('reports $what as unresolved', () {
        expect(_commands(code).unresolved, hasLength(1));
      });
    }

    test('fails on what does not parse', () {
      expect(() => _scan('void broken( {'), throwsA(anything));
    });

    test('finds an event stream however it is filtered', () {
      final surface = _events(r'''
        Stream<int> get one => _on('one');
        Stream<int> get two => _on("two");
        Stream<int> get three => MeteorNative.instance.events
            .where((event) => event.name == 'three');
        Stream<int> get kinds => MeteorNative.instance.events
            .where((e) => lifecycle.contains(e.name));
      ''');
      expect(surface.events, [
        'first_kind',
        'one',
        'second_kind',
        'three',
        'two',
      ]);
      expect(surface.unresolved, isEmpty);
    });

    for (final (what, code) in const [
      ('no filter', 'void f() => MeteorNative.instance.events.listen(print);'),
      (
        'a filter on something else',
        'get f => MeteorNative.instance.events.where((e) => e.ok);',
      ),
      (
        'a set that is not spelled out',
        'get f => MeteorNative.instance.events.where((e) => s().contains(e.name));',
      ),
    ]) {
      test('reports an event stream with $what as unresolved', () {
        expect(_events(code).unresolved, hasLength(1));
      });
    }
  });

  test('the manifest is what lib asks for', () {
    final surface = scanDartSurface(libSources());
    final file = File(_manifestPath);
    final current = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
    final registered = (current['unresolved'] as Map).cast<String, String>();
    expect(
      surface.unresolved.toList(),
      registered.keys.toList()..sort(),
      reason: 'A name that is not spelled out needs a reason in the manifest',
    );
    final found = {
      'commands': surface.commands.toList(),
      'events': surface.events.toList(),
      'unresolved': registered,
      'eventsWithoutProducer': current['eventsWithoutProducer'],
    };
    final encoded = '${const JsonEncoder.withIndent('  ').convert(found)}\n';
    if (Platform.environment['UPDATE_DART_SURFACE'] != null) {
      file.writeAsStringSync(encoded);
    }
    expect(file.readAsStringSync(), encoded);
  });
}
