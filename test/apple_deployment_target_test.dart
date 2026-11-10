import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

/// Keeps the Rust libraries built for the system version the Xcode projects
/// declare. Flutter builds them for a deployment version of its own unless
/// `pubspec.yaml` states the project's as a user-define of each build hook
/// (`CargoLibrary` in `packages/meteor_cargo`), and a library built for a
/// later system than the app claims to run on fails only on the older one.
class _Platform {
  const _Platform({
    required this.os,
    required this.project,
    required this.setting,
    required this.define,
  });

  /// As hooks name it in `targetOSes`.
  final String os;
  final String project;
  final String setting;
  final String define;
}

const _platforms = [
  _Platform(
    os: 'OS.iOS',
    project: 'ios/Runner.xcodeproj/project.pbxproj',
    setting: 'IPHONEOS_DEPLOYMENT_TARGET',
    define: 'ios_deployment_target',
  ),
  _Platform(
    os: 'OS.macOS',
    project: 'macos/Runner.xcodeproj/project.pbxproj',
    setting: 'MACOSX_DEPLOYMENT_TARGET',
    define: 'macos_deployment_target',
  ),
];

/// Every value [setting] has in the configurations of [project].
Set<String> _declaredTargets(String project, String setting) => {
  for (final match in RegExp(
    '\\b$setting = ([^;]+);',
  ).allMatches(File(project).readAsStringSync()))
    match[1]!,
};

/// The source of every build hook that builds a Rust library, by package.
Map<String, String> _cargoHooks() {
  final hooks = <String, String>{};
  final packageRoots = [
    Directory.current,
    ...Directory('packages').listSync().whereType<Directory>(),
  ];
  for (final root in packageRoots) {
    final hook = File('${root.path}/hook/build.dart');
    final pubspec = File('${root.path}/pubspec.yaml');
    if (!hook.existsSync()) {
      continue;
    }
    final source = hook.readAsStringSync();
    if (source.contains('CargoLibrary(')) {
      final name = (loadYaml(pubspec.readAsStringSync()) as YamlMap)['name'];
      hooks[name as String] = source;
    }
  }
  return hooks;
}

/// Whether the hook with [source] builds for [os]: every hook does unless
/// its `targetOSes` leave it out.
bool _buildsFor(String os, String source) =>
    !source.contains('targetOSes:') || source.contains(os);

void main() {
  final pubspec = loadYaml(File('pubspec.yaml').readAsStringSync()) as YamlMap;
  final userDefines = (pubspec['hooks'] as YamlMap)['user_defines'] as YamlMap;
  final hooks = _cargoHooks();

  test('the hooks building Rust libraries are found', () {
    expect(hooks.keys, containsAll(['meteor', 'meteor_files']));
    expect(_buildsFor('OS.macOS', hooks['meteor_files']!), isTrue);
    expect(_buildsFor('OS.iOS', hooks['meteor_files']!), isFalse);
  });

  for (final platform in _platforms) {
    test('Rust libraries are built for the ${platform.setting} of the Xcode '
        'project', () {
      final declared = _declaredTargets(platform.project, platform.setting);
      expect(
        declared,
        hasLength(1),
        reason: '${platform.project} declares several deployment targets',
      );
      for (final MapEntry(key: package, value: source) in hooks.entries) {
        final defines = userDefines[package] as YamlMap?;
        expect(
          defines?[platform.define],
          _buildsFor(platform.os, source) ? declared.single : isNull,
          reason:
              'hooks.user_defines.$package.${platform.define} in '
              'pubspec.yaml against ${platform.setting} in '
              '${platform.project}',
        );
      }
    });
  }
}
