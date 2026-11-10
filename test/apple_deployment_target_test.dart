import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yaml/yaml.dart';

/// Keeps one minimum system version for everything built for iOS and macOS:
/// every target of the Xcode projects, the Swift packages of the plugins in
/// `packages/`, and the Rust libraries. Flutter builds those for a deployment
/// version of its own unless `pubspec.yaml` states the project's as a
/// user-define of each build hook (`CargoLibrary` in `packages/meteor_cargo`),
/// and a part built for a later system than the app claims to run on fails
/// only on the older one.
class _Platform {
  const _Platform({
    required this.os,
    required this.project,
    required this.setting,
    required this.define,
    required this.swiftPlatform,
    required this.targets,
  });

  /// As hooks name it in `targetOSes`.
  final String os;
  final String project;
  final String setting;
  final String define;

  /// As `Package.swift` names it in `platforms`.
  final String swiftPlatform;

  /// The targets the project is known to have, so that a target the parsing
  /// below no longer finds fails instead of going unchecked.
  final Set<String> targets;

  String get directory => project.split('/').first;
}

const _platforms = [
  _Platform(
    os: 'OS.iOS',
    project: 'ios/Runner.xcodeproj/project.pbxproj',
    setting: 'IPHONEOS_DEPLOYMENT_TARGET',
    define: 'ios_deployment_target',
    swiftPlatform: 'iOS',
    targets: {'Runner', 'RunnerTests', 'NotificationService', 'ShareExtension'},
  ),
  _Platform(
    os: 'OS.macOS',
    project: 'macos/Runner.xcodeproj/project.pbxproj',
    setting: 'MACOSX_DEPLOYMENT_TARGET',
    define: 'macos_deployment_target',
    swiftPlatform: 'macOS',
    targets: {
      'Runner',
      'RunnerTests',
      'NotificationService',
      'ShareExtension',
      'Flutter Assemble',
    },
  ),
];

/// What [setting] is for each configuration of each target of [project], as
/// `target (configuration)`: the target's own value, or else the project's.
Map<String, String?> _targetSettings(String project, String setting) {
  final source = File(project).readAsStringSync();
  final own = <String, String?>{
    for (final configuration in RegExp(
      r'(\w{24}) /\* \w+ \*/ = \{\s*isa = XCBuildConfiguration;'
      r'.*?buildSettings = \{(.*?)\n\t\t\t\};',
      dotAll: true,
    ).allMatches(source))
      configuration[1]!: RegExp('\\b$setting = ([^;]+);')
          .firstMatch(configuration[2]!)?[1],
  };
  final lists = RegExp(
    r'/\* Build configuration list for (PBXProject|PBX\w+Target) "([^"]+)" \*/'
    r' = \{.*?buildConfigurations = \((.*?)\);',
    dotAll: true,
  ).allMatches(source);
  Map<String, String?> configurations(RegExpMatch list) => {
    for (final entry in RegExp(r'(\w{24}) /\* (\w+) \*/').allMatches(list[3]!))
      entry[2]!: own[entry[1]!],
  };
  final ofProject = configurations(
    lists.singleWhere((list) => list[1] == 'PBXProject'),
  );
  return {
    for (final list in lists.where((list) => list[1] != 'PBXProject'))
      for (final MapEntry(key: name, :value) in configurations(list).entries)
        '${list[2]} ($name)': value ?? ofProject[name],
  };
}

/// The `.xcconfig` files in [directory] that set [setting], which the project
/// file would not show.
List<String> _xcconfigsSetting(String directory, String setting) => [
  for (final file in Directory(directory).listSync(recursive: true))
    if (file is File &&
        file.path.endsWith('.xcconfig') &&
        file.readAsStringSync().contains(setting))
      file.path,
];

/// The version each `Package.swift` under `packages/` declares for
/// [swiftPlatform], by path.
///
/// A package naming the platform in another form, such as `.v26`, has no
/// version here rather than no entry, so that it fails instead of going
/// unchecked.
Map<String, String?> _swiftPackagePlatforms(String swiftPlatform) => {
  for (final file in Directory('packages').listSync(recursive: true))
    if (file is File && file.uri.pathSegments.last == 'Package.swift')
      if (file.readAsStringSync() case final source
          when source.contains('.$swiftPlatform('))
        file.path: RegExp('\\.$swiftPlatform\\("([^"]+)"\\)')
            .firstMatch(source)?[1],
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
    final declared = (userDefines['meteor'] as YamlMap)[platform.define];

    test('every target of ${platform.project} is built for the '
        '${platform.setting} in pubspec.yaml', () {
      final settings = _targetSettings(platform.project, platform.setting);
      expect(
        {for (final key in settings.keys) key.split(' (').first},
        platform.targets,
        reason: 'the targets of ${platform.project}',
      );
      expect(settings, hasLength(platform.targets.length * 3));
      expect(settings.values, everyElement(declared), reason: '$settings');
      expect(
        File(platform.project).readAsStringSync(),
        isNot(contains('${platform.setting}[')),
        reason: 'a conditional setting overrides the one compared here',
      );
      expect(
        _xcconfigsSetting(platform.directory, platform.setting),
        isEmpty,
        reason: 'a configuration file overrides the project',
      );
    });

    test('the Swift packages of the plugins are built for the '
        '${platform.setting} of the Xcode project', () {
      final packages = _swiftPackagePlatforms(platform.swiftPlatform);
      expect(packages, isNotEmpty);
      expect(packages.values, everyElement(declared), reason: '$packages');
    });

    test('Rust libraries are built for the ${platform.setting} of the Xcode '
        'project', () {
      for (final MapEntry(key: package, value: source) in hooks.entries) {
        final defines = userDefines[package] as YamlMap?;
        expect(
          defines?[platform.define],
          _buildsFor(platform.os, source) ? declared : isNull,
          reason:
              'hooks.user_defines.$package.${platform.define} in '
              'pubspec.yaml against ${platform.setting} in '
              '${platform.project}',
        );
      }
    });
  }
}
