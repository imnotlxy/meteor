import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/xcode_project.dart';

/// Keeps one minimum system version for what the Xcode projects build: every
/// target, and the Swift packages of the plugins in `packages/`. A part built
/// for a later system than the app claims to run on fails only on the older
/// one.
///
/// The Rust libraries are left to the version Flutter builds code assets
/// for, which is the one it writes into their frameworks' `Info.plist`; see
/// `CargoLibrary` in `packages/meteor_cargo` and
/// `tool/apple_minimum_versions.dart`, which checks built bundles.
class _Platform {
  const _Platform({
    required this.project,
    required this.setting,
    required this.swiftPlatform,
    required this.targets,
  });

  final String project;
  final String setting;

  /// As `Package.swift` names it in `platforms`.
  final String swiftPlatform;

  /// The targets the project is known to have, so that a target the parsing
  /// below no longer finds fails instead of going unchecked.
  final Set<String> targets;

  String get directory => project.split('/').first;
}

const _platforms = [
  _Platform(
    project: 'ios/Runner.xcodeproj/project.pbxproj',
    setting: 'IPHONEOS_DEPLOYMENT_TARGET',
    swiftPlatform: 'iOS',
    targets: {'Runner', 'RunnerTests', 'NotificationService', 'ShareExtension'},
  ),
  _Platform(
    project: 'macos/Runner.xcodeproj/project.pbxproj',
    setting: 'MACOSX_DEPLOYMENT_TARGET',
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

void main() {
  for (final platform in _platforms) {
    final settings = xcodeTargetSettings(platform.project, platform.setting);

    test('every target of ${platform.project} is built for one '
        '${platform.setting}', () {
      expect(
        {for (final key in settings.keys) key.split(' (').first},
        platform.targets,
        reason: 'the targets of ${platform.project}',
      );
      expect(settings, hasLength(platform.targets.length * 3));
      expect(settings.values.toSet(), hasLength(1), reason: '$settings');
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
      expect(
        packages.values,
        everyElement(settings.values.first),
        reason: '$packages',
      );
    });
  }
}
