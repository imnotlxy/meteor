import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Keeps the macOS share extension linking the Rust hub while its process
/// starts. The sandbox refuses an extension the app's `hub.framework` once it
/// runs unless the app is in `/Applications`, so loading it at run time works
/// on a developer's machine and fails elsewhere, which no build would show.
const _projectPath = 'macos/Runner.xcodeproj/project.pbxproj';
const _stubPath = 'macos/hub.tbd';
const _hubFfiPath = 'native/hub/src/ffi';
const _extensionBundleIds = ['cc.lxy.meteor.ShareExtension'];
const _hubInstallName = '@rpath/hub.framework/hub';
const _linkStubFlag = r'"-Wl,-needed_library,$(SRCROOT)/hub.tbd"';

/// From `Contents/PlugIns/X.appex/Contents/MacOS` to the app's `Frameworks`.
const _appFrameworksRunpath = '"@executable_path/../../../../Frameworks"';

/// The build settings of every configuration of the target with [bundleId].
List<String> _buildSettings(String project, String bundleId) => [
  for (final match in RegExp(
    r'isa = XCBuildConfiguration;.*?buildSettings = \{(.*?)\n\t\t\t\};',
    dotAll: true,
  ).allMatches(project))
    if (match[1]!.contains('PRODUCT_BUNDLE_IDENTIFIER = $bundleId;')) match[1]!,
];

/// The values of the list setting [name], empty when it is not set.
List<String> _listSetting(String buildSettings, String name) {
  final match = RegExp(
    '\\b$name = \\((.*?)\\);',
    dotAll: true,
  ).firstMatch(buildSettings);
  return [
    for (final line in (match?[1] ?? '').split('\n'))
      if (line.trim().isNotEmpty) line.trim().replaceFirst(RegExp(r',$'), ''),
  ];
}

Set<String> _exportedHubFunctions() => {
  for (final file in Directory(_hubFfiPath).listSync(recursive: true))
    if (file is File && file.path.endsWith('.rs'))
      for (final match in RegExp(
        r'pub (?:unsafe )?extern "C" fn (\w+)',
      ).allMatches(file.readAsStringSync()))
        match[1]!,
};

void main() {
  final project = File(_projectPath).readAsStringSync();
  final stub = File(_stubPath).readAsStringSync();
  final exported = _exportedHubFunctions();

  test('every macOS extension links the hub when it starts', () {
    for (final bundleId in _extensionBundleIds) {
      final configurations = _buildSettings(project, bundleId);
      expect(configurations, hasLength(3), reason: bundleId);
      for (final settings in configurations) {
        expect(
          _listSetting(settings, 'OTHER_LDFLAGS'),
          contains(_linkStubFlag),
          reason: '$bundleId does not link $_stubPath',
        );
        expect(
          _listSetting(settings, 'LD_RUNPATH_SEARCH_PATHS'),
          contains(_appFrameworksRunpath),
          reason: '$bundleId does not look in the app for the hub',
        );
      }
    }
  });

  test('the stub stands for the hub the app bundles', () {
    expect(stub, contains("install-name:    '$_hubInstallName'"));
    final symbols = RegExp(r'symbols:\s*\[(.*?)\]').firstMatch(stub)?[1];
    expect(symbols, isNotNull);
    for (final symbol in symbols!.split(',').map((symbol) => symbol.trim())) {
      expect(symbol, startsWith('_'));
      expect(exported, contains(symbol.substring(1)));
    }
  });
}
