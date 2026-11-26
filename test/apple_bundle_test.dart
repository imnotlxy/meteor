import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

import 'support/xcode_project.dart';

/// Checks what App Store Connect requires of each bundle of the iOS and macOS
/// builds: a privacy manifest the target copies into its bundle, one build
/// number and version shared by the app and its extensions, the export
/// compliance answer in the app's `Info.plist` and, for the Mac App Store, the
/// app's category and entitlements macOS knows.

const _platforms = ['ios', 'macos'];
const _extensions = ['NotificationService', 'ShareExtension'];
const _targets = ['Runner', ..._extensions];

/// The reasons Apple accepts for each category of required reason API.
const _reasons = {
  'NSPrivacyAccessedAPICategoryFileTimestamp': {
    'DDA9.1',
    'C617.1',
    '3B52.1',
    '0A2A.1',
  },
  'NSPrivacyAccessedAPICategorySystemBootTime': {'35F9.1', '8FFB.1', '3D61.1'},
  'NSPrivacyAccessedAPICategoryDiskSpace': {
    '85F4.1',
    'E174.1',
    '7D9E.1',
    'B728.1',
  },
  'NSPrivacyAccessedAPICategoryActiveKeyboards': {'3EC4.1', '54BD.1'},
  'NSPrivacyAccessedAPICategoryUserDefaults': {
    'CA92.1',
    '1C8F.1',
    'C56D.1',
    'AC6B.1',
  },
};

/// The entitlements Apple documents for macOS apps. Code signing takes any
/// key, but App Store Connect rejects a bundle with one macOS does not know.
const _macosEntitlements = {
  'com.apple.developer.aps-environment',
  'com.apple.developer.usernotifications.time-sensitive',
  'com.apple.security.app-sandbox',
  'com.apple.security.application-groups',
  'com.apple.security.assets.movies.read-only',
  'com.apple.security.assets.movies.read-write',
  'com.apple.security.assets.music.read-only',
  'com.apple.security.assets.music.read-write',
  'com.apple.security.assets.pictures.read-only',
  'com.apple.security.assets.pictures.read-write',
  'com.apple.security.cs.allow-jit',
  'com.apple.security.device.audio-input',
  'com.apple.security.device.bluetooth',
  'com.apple.security.device.camera',
  'com.apple.security.device.usb',
  'com.apple.security.files.downloads.read-only',
  'com.apple.security.files.downloads.read-write',
  'com.apple.security.files.user-selected.read-only',
  'com.apple.security.files.user-selected.read-write',
  'com.apple.security.network.client',
  'com.apple.security.network.server',
  'com.apple.security.personal-information.addressbook',
  'com.apple.security.personal-information.calendars',
  'com.apple.security.personal-information.location',
  'com.apple.security.personal-information.photos-library',
  'com.apple.security.print',
};

const _fileTimestamp = 'NSPrivacyAccessedAPICategoryFileTimestamp';
const _diskSpace = 'NSPrivacyAccessedAPICategoryDiskSpace';
const _systemBootTime = 'NSPrivacyAccessedAPICategorySystemBootTime';

/// The reasons each target gives for the required reason APIs its code uses,
/// by platform and target; see the pull request that added the manifests for
/// where each one comes from. A category missing here fails the upload.
const _accessedApis = {
  'ios': {
    'Runner': {
      _fileTimestamp: {'C617.1'},
      _diskSpace: {'E174.1'},
      _systemBootTime: {'35F9.1'},
    },
    'NotificationService': {
      _fileTimestamp: {'C617.1'},
      _diskSpace: {'E174.1'},
    },
    'ShareExtension': {
      _fileTimestamp: {'3B52.1', 'C617.1'},
      _diskSpace: {'E174.1'},
    },
  },
  'macos': {
    'Runner': {
      _fileTimestamp: {'3B52.1', 'C617.1'},
      _diskSpace: {'E174.1'},
    },
    'NotificationService': {
      _fileTimestamp: {'C617.1'},
      _diskSpace: {'E174.1'},
    },
    'ShareExtension': {
      _fileTimestamp: {'3B52.1', 'C617.1'},
      _diskSpace: {'E174.1'},
    },
  },
};

/// What the push gateway and FCM receive and keep in their logs, as
/// PRIVACY.md describes it: the push token, the random identifier of the
/// account, and the room ID, message ID and unread count. The gateway logs
/// them together, so all of them count as linked to the user.
final _collectedByApp = [
  for (final type in ['DeviceID', 'UserID', 'OtherDataTypes'])
    {
      'NSPrivacyCollectedDataType': 'NSPrivacyCollectedDataType$type',
      'NSPrivacyCollectedDataTypeLinked': true,
      'NSPrivacyCollectedDataTypeTracking': false,
      'NSPrivacyCollectedDataTypePurposes': [
        'NSPrivacyCollectedDataTypePurposeAppFunctionality',
      ],
    },
];

/// The value of a property list in XML form, failing on anything else.
Object _plistValue(XmlElement element) => switch (element.name.local) {
  'dict' => _plistDict(element),
  'array' => [for (final child in element.childElements) _plistValue(child)],
  'string' => element.innerText,
  'integer' => int.parse(element.innerText),
  'true' => true,
  'false' => false,
  final other => throw FormatException('<$other> in a property list'),
};

Map<String, Object> _plistDict(XmlElement dict) {
  final children = dict.childElements.toList();
  if (children.length.isOdd) {
    throw const FormatException('a <dict> with a key and no value');
  }
  final entries = <String, Object>{};
  for (var i = 0; i < children.length; i += 2) {
    if (children[i].name.local != 'key') {
      throw FormatException('<${children[i].name.local}> where a key belongs');
    }
    final key = children[i].innerText;
    if (entries.containsKey(key)) {
      throw FormatException('$key twice in one <dict>');
    }
    entries[key] = _plistValue(children[i + 1]);
  }
  return entries;
}

Map<String, Object> _readPlist(String path) {
  final root = XmlDocument.parse(File(path).readAsStringSync()).rootElement;
  expect(root.name.local, 'plist', reason: path);
  expect(root.childElements, hasLength(1), reason: path);
  return _plistDict(root.childElements.single);
}

/// Whether the Xcode project at [project] copies `<target>/[file]` into the
/// bundle of [target], either as a file of its Resources phase or as a file
/// of a folder Xcode keeps in sync with the target.
bool _isResourceOf(String project, String target, String file) {
  final source = File(project).readAsStringSync();
  final native = RegExp(
    '\\w{24} /\\* $target \\*/ = \\{\\s*isa = PBXNativeTarget;(.*?)\\n\\t\\t\\};',
    dotAll: true,
  ).firstMatch(source)![1]!;

  final synced = RegExp(
    r'fileSystemSynchronizedGroups = \((.*?)\);',
    dotAll: true,
  ).firstMatch(native)?[1];
  for (final group in RegExp(r'(\w{24}) /\*').allMatches(synced ?? '')) {
    final definition = RegExp(
      '${group[1]} /\\* [^*]+ \\*/ = \\{isa = PBXFileSystemSynchronizedRootGroup;'
      '.*?path = ([^;]+);',
    ).firstMatch(source);
    if (definition?[1] != target) {
      continue;
    }
    final exceptions = RegExp(
      'membershipExceptions = \\(([^)]*)\\);\\s*target = \\w{24} /\\* $target \\*/;',
    ).allMatches(source).map((match) => match[1]!);
    return !exceptions.any((listed) => listed.contains(RegExp('\\b$file,')));
  }

  final phases = RegExp(r'(\w{24}) /\* Resources \*/,')
      .allMatches(native)
      .map((match) => match[1]!);
  for (final phase in phases) {
    final files = RegExp(
      '$phase /\\* Resources \\*/ = \\{\\s*isa = PBXResourcesBuildPhase;'
      '.*?files = \\((.*?)\\);',
      dotAll: true,
    ).firstMatch(source)![1]!;
    for (final buildFile in RegExp(
      '(\\w{24}) /\\* ${RegExp.escape(file)} in Resources \\*/',
    ).allMatches(files)) {
      final reference = RegExp(
        '${buildFile[1]} /\\* [^*]+ \\*/ = \\{isa = PBXBuildFile; '
        'fileRef = (\\w{24})',
      ).firstMatch(source)![1]!;
      final path = RegExp(
        '$reference /\\* [^*]+ \\*/ = \\{isa = PBXFileReference;[^}]*?'
        'path = ([^;]+);',
      ).firstMatch(source)![1]!;
      final group = RegExp(
        '\\w{24} /\\* $target \\*/ = \\{\\s*isa = PBXGroup;\\s*children = '
        '\\([^)]*$reference[^)]*\\);\\s*path = $target;',
      );
      if (path == file && group.hasMatch(source)) {
        return true;
      }
    }
  }
  return false;
}

/// The files [xcconfig] includes, itself first, following `#include` and
/// `#include?` relative to the including file; a missing file is listed but
/// not followed, as Flutter only generates its own while building.
List<String> _includedConfigs(String xcconfig) {
  final file = File(xcconfig);
  if (!file.existsSync()) {
    return [xcconfig];
  }
  return [
    xcconfig,
    for (final include in RegExp(
      r'^#include\??\s+"([^"]+)"',
      multiLine: true,
    ).allMatches(file.readAsStringSync()))
      ..._includedConfigs(file.parent.uri.resolve(include[1]!).toFilePath()),
  ];
}

/// The path of the file or group [id] refers to in [source], relative to
/// the project's directory, joining the paths of the groups that hold it.
String _projectRelativePath(String source, String id) {
  final segments = <String>[];
  for (String? current = id; current != null;) {
    final body = RegExp(
      '\\b$current /\\* [^*]+ \\*/ = \\{(.*?)\\};',
      dotAll: true,
    ).firstMatch(source)![1]!;
    expect(body, contains('sourceTree = "<group>";'), reason: current);
    final path = RegExp(r'\bpath = "?([^;"]+)"?;').firstMatch(body)?[1];
    if (path != null) {
      segments.insert(0, path);
    }
    current = RegExp(
      '(\\w{24}) /\\* [^*]+ \\*/ = \\{\\s*isa = PBXGroup;\\s*'
      'children = \\([^)]*\\b$current\\b',
    ).firstMatch(source)?[1];
  }
  return segments.join('/');
}

/// The `.xcconfig` file each configuration of [target] in [project] is based
/// on, by configuration name: the target's own, else the project's.
Map<String, String> _baseConfigs(String project, String target) {
  final source = File(project).readAsStringSync();
  final projectDirectory = File(project).parent.parent.path;
  String? base(String configuration) {
    final reference = RegExp(
      '$configuration /\\* \\w+ \\*/ = \\{\\s*isa = XCBuildConfiguration;'
      '\\s*baseConfigurationReference = (\\w{24})',
    ).firstMatch(source)?[1];
    return reference == null
        ? null
        : '$projectDirectory/${_projectRelativePath(source, reference)}';
  }

  Map<String, String> configurations(String list) => {
    for (final entry in RegExp(r'(\w{24}) /\* (\w+) \*/').allMatches(
      RegExp(
        '/\\* Build configuration list for $list \\*/ = \\{.*?'
        'buildConfigurations = \\((.*?)\\);',
        dotAll: true,
      ).firstMatch(source)![1]!,
    ))
      entry[2]!: ?base(entry[1]!),
  };
  return {
    ...configurations('PBXProject "Runner"'),
    ...configurations('PBXNativeTarget "$target"'),
  };
}

void main() {
  for (final platform in _platforms) {
    final project = '$platform/Runner.xcodeproj/project.pbxproj';

    group(platform, () {
      for (final target in _targets) {
        final manifestPath = '$platform/$target/PrivacyInfo.xcprivacy';

        test('$target has a privacy manifest declaring no tracking', () {
          final manifest = _readPlist(manifestPath);
          expect(manifest['NSPrivacyTracking'], isFalse);
          expect(manifest['NSPrivacyTrackingDomains'], isEmpty);
          expect(
            manifest.keys,
            unorderedEquals([
              'NSPrivacyTracking',
              'NSPrivacyTrackingDomains',
              'NSPrivacyCollectedDataTypes',
              'NSPrivacyAccessedAPITypes',
            ]),
          );
        });

        test('$target gives the accepted reasons for the APIs it uses', () {
          final manifest = _readPlist(manifestPath);
          final declared = <String, Set<String>>{};
          for (final entry
              in (manifest['NSPrivacyAccessedAPITypes']! as List<Object>)
                  .cast<Map<String, Object>>()) {
            expect(
              entry.keys,
              unorderedEquals([
                'NSPrivacyAccessedAPIType',
                'NSPrivacyAccessedAPITypeReasons',
              ]),
            );
            final category = entry['NSPrivacyAccessedAPIType']! as String;
            final reasons =
                (entry['NSPrivacyAccessedAPITypeReasons']! as List<Object>)
                    .cast<String>();
            expect(declared, isNot(contains(category)));
            expect(reasons.toSet(), hasLength(reasons.length));
            declared[category] = reasons.toSet();
          }
          final expected = _accessedApis[platform]![target]!;
          expect(declared, expected);
          for (final MapEntry(key: category, value: reasons)
              in expected.entries) {
            expect(reasons, everyElement(isIn(_reasons[category]!)));
          }
        });

        test('$target declares the data it collects', () {
          expect(
            _readPlist(manifestPath)['NSPrivacyCollectedDataTypes'],
            unorderedEquals(target == 'Runner' ? _collectedByApp : []),
          );
        });

        test('$target copies its privacy manifest into its bundle', () {
          expect(File(manifestPath).existsSync(), isTrue);
          expect(
            _isResourceOf(project, target, 'PrivacyInfo.xcprivacy'),
            isTrue,
          );
        });
      }

      test('the extensions take the version and build number of the app', () {
        final app = _readPlist('$platform/Runner/Info.plist');
        expect(app['CFBundleVersion'], r'$(FLUTTER_BUILD_NUMBER)');
        expect(app['CFBundleShortVersionString'], r'$(FLUTTER_BUILD_NAME)');
        for (final MapEntry(:key, :value) in {
          'CURRENT_PROJECT_VERSION': r'"$(FLUTTER_BUILD_NUMBER)"',
          'MARKETING_VERSION': r'"$(FLUTTER_BUILD_NAME)"',
        }.entries) {
          final settings = xcodeTargetSettings(project, key);
          for (final extension in _extensions) {
            for (final configuration in ['Debug', 'Release', 'Profile']) {
              expect(
                settings['$extension ($configuration)'],
                value,
                reason: '$key of $extension ($configuration)',
              );
            }
          }
        }
        for (final extension in _extensions) {
          final plist = _readPlist('$platform/$extension/Info.plist');
          expect(plist, isNot(contains('CFBundleVersion')));
          expect(plist, isNot(contains('CFBundleShortVersionString')));
          final bases = _baseConfigs(project, extension);
          expect(bases.keys, unorderedEquals(['Debug', 'Release', 'Profile']));
          for (final MapEntry(key: configuration, value: base)
              in bases.entries) {
            expect(
              _includedConfigs(base),
              contains(endsWith('Generated.xcconfig')),
              reason:
                  '$extension ($configuration) needs the build number '
                  'Flutter writes into its generated configuration',
            );
          }
        }
      });

      test('the app declares only exempt encryption', () {
        expect(
          _readPlist('$platform/Runner/Info.plist'),
          containsPair('ITSAppUsesNonExemptEncryption', false),
        );
      });

      if (platform == 'macos') {
        test('every entitlement is one macOS knows', () {
          final files = Directory(platform)
              .listSync(recursive: true)
              .whereType<File>()
              .where((file) => file.path.endsWith('.entitlements'))
              .toList();
          expect(files, isNotEmpty);
          for (final file in files) {
            expect(
              _readPlist(file.path).keys.toSet().difference(_macosEntitlements),
              isEmpty,
              reason: file.path,
            );
          }
        });

        test('the app names its Mac App Store category', () {
          expect(
            _readPlist('$platform/Runner/Info.plist'),
            containsPair(
              'LSApplicationCategoryType',
              'public.app-category.social-networking',
            ),
          );
        });
      }
    });
  }

  group('tool/build_number.sh', skip: Platform.isWindows, () {
    late Directory scratch;
    late String script;

    setUp(() {
      scratch = Directory.systemTemp.createTempSync('meteor-build-number-');
      script = File('tool/build_number.sh').absolute.path;
    });
    tearDown(() => scratch.deleteSync(recursive: true));

    ProcessResult git(String directory, List<String> arguments) {
      final result = Process.runSync(
        'git',
        [
          '-c',
          'user.name=Meteor',
          '-c',
          'user.email=meteor@example.invalid',
          '-c',
          'init.defaultBranch=main',
          '-c',
          'protocol.file.allow=always',
          ...arguments,
        ],
        workingDirectory: directory,
        environment: _isolatedGit,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return result;
    }

    /// A checkout at [path] with the script at its top and [commits] commits.
    String checkout(String path, int commits) {
      Directory('$path/tool').createSync(recursive: true);
      File(script).copySync('$path/tool/build_number.sh');
      git(path, ['init', '-q']);
      for (var i = 0; i < commits; i++) {
        File('$path/file').writeAsStringSync('$i');
        git(path, ['add', '-A']);
        git(path, ['commit', '-q', '-m', 'commit $i']);
      }
      return path;
    }

    ProcessResult run(String checkout) => Process.runSync(
      '$checkout/tool/build_number.sh',
      [],
      environment: _isolatedGit,
    );

    test('prints the number of commits up to HEAD', () {
      final repository = checkout('${scratch.path}/full', 3);
      final result = run(repository);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stdout, '3\n');
    });

    test('fails in a shallow clone', () {
      final repository = checkout('${scratch.path}/full', 3);
      git(scratch.path, [
        'clone',
        '-q',
        '--depth',
        '1',
        Uri.directory(repository).toString(),
        'shallow',
      ]);
      final result = run('${scratch.path}/shallow');
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('shallow'));
    });

    test('fails without git and passes on what git said', () {
      final copy = '${scratch.path}/copy';
      Directory('$copy/tool').createSync(recursive: true);
      File(script).copySync('$copy/tool/build_number.sh');
      final result = run(copy);
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('not a git checkout'));
      expect(result.stderr, contains('git said: fatal: not a git repository'));
    });

    test('fails in a copy inside another checkout', () {
      final outer = checkout('${scratch.path}/outer', 2);
      final copy = '$outer/nested';
      Directory('$copy/tool').createSync(recursive: true);
      File(script).copySync('$copy/tool/build_number.sh');
      final result = run(copy);
      expect(result.exitCode, isNot(0));
      expect(result.stdout, isEmpty);
      expect(result.stderr, contains('not the top of a git checkout'));
    });

    for (final (change, path, edit) in [
      ('a changed file', 'file', 'changed'),
      ('a new file', 'new', 'new'),
    ]) {
      test('fails with $change in the tree', () {
        final repository = checkout('${scratch.path}/full', 2);
        File('$repository/$path').writeAsStringSync(edit);
        final result = run(repository);
        expect(result.exitCode, isNot(0));
        expect(result.stdout, isEmpty);
        expect(result.stderr, contains('uncommitted changes'));
        expect(result.stderr, contains(path));
      });
    }
  });

  group('just', skip: Platform.isWindows, () {
    late Directory scratch;

    setUp(() {
      scratch = Directory.systemTemp.createTempSync('meteor-just-build-');
    });
    tearDown(() => scratch.deleteSync(recursive: true));

    File recordedFlutterArguments() =>
        File('${scratch.path}/flutter-arguments');
    File dartArguments() => File('${scratch.path}/dart-arguments');

    /// Runs `just [arguments]` in a clean checkout of the justfile,
    /// `tool/build_number.sh` and `tool/play_abis.sh` with [commits] commits,
    /// with a `flutter` and a `dart` that record their arguments in
    /// [recordedFlutterArguments] and [dartArguments], and a `tool/fcm.sh`
    /// that changes a tracked file like enabling FCM does. A
    /// [failingPlayAbis] replaces `tool/play_abis.sh` with one that fails.
    ProcessResult runJust(
      List<String> arguments, {
      int commits = 4,
      bool failingPlayAbis = false,
    }) {
      final checkout = '${scratch.path}/checkout';
      final bin = Directory('${scratch.path}/bin')..createSync();
      final recorded = recordedFlutterArguments();
      Directory('$checkout/tool').createSync(recursive: true);
      File('justfile').copySync('$checkout/justfile');
      for (final script in ['build_number.sh', 'play_abis.sh']) {
        File('tool/$script').copySync('$checkout/tool/$script');
      }
      if (failingPlayAbis) {
        File('$checkout/tool/play_abis.sh')
            .writeAsStringSync('#!/bin/sh\nexit 1\n');
      }
      File('$checkout/tool/fcm.sh').writeAsStringSync(
        '#!/bin/sh\necho enabled >> "\$(dirname "\$0")/../pubspec.yaml"\n',
      );
      File('${bin.path}/flutter').writeAsStringSync(
        '#!/bin/sh\nprintf "%s\\n" "\$@" > "${recorded.path}"\n',
      );
      File('${bin.path}/dart').writeAsStringSync(
        '#!/bin/sh\nprintf "%s\\n" "\$@" > "${dartArguments().path}"\n',
      );
      for (final executable in [
        '$checkout/tool/fcm.sh',
        '$checkout/tool/play_abis.sh',
        '${bin.path}/flutter',
        '${bin.path}/dart',
      ]) {
        expect(Process.runSync('chmod', ['+x', executable]).exitCode, 0);
      }
      ProcessResult git(List<String> arguments) {
        final result = Process.runSync(
          'git',
          [
            '-c',
            'user.name=Meteor',
            '-c',
            'user.email=meteor@example.invalid',
            ...arguments,
          ],
          workingDirectory: checkout,
          environment: _isolatedGit,
        );
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return result;
      }

      git(['init', '-q']);
      for (var i = 0; i < commits; i++) {
        File('$checkout/pubspec.yaml').writeAsStringSync('$i\n');
        git(['add', '-A']);
        git(['commit', '-q', '-m', 'commit $i']);
      }
      return Process.runSync(
        'just',
        arguments,
        workingDirectory: checkout,
        environment: {
          ..._isolatedGit,
          'PATH': '${bin.path}:${Platform.environment['PATH']}',
        },
      );
    }

    /// What `flutter` was run with by `just [arguments]`, see [runJust].
    List<String> flutterArguments(List<String> arguments, {int commits = 4}) {
      final result = runJust(arguments, commits: commits);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return recordedFlutterArguments().readAsLinesSync();
    }

    for (final target in ['apk', 'ios', 'ipa', 'macos']) {
      test('build $target numbers the build by the commit count', () {
        expect(flutterArguments(['build', target, '--release']), [
          'build',
          target,
          '--build-number',
          '4',
          '--release',
        ]);
      });
    }

    for (final recipe in ['build', 'fcm-build']) {
      test('$recipe appbundle numbers the build and carries the Play ABIs', () {
        expect(flutterArguments([recipe, 'appbundle']), [
          'build',
          'appbundle',
          '--build-number',
          '4',
          '--target-platform',
          'android-arm,android-arm64,android-x64',
        ]);
      });
    }

    for (final recipe in ['build', 'fcm-build']) {
      test('$recipe appbundle stops when the Play ABIs are unknown', () {
        final result = runJust([recipe, 'appbundle'], failingPlayAbis: true);
        expect(result.exitCode, isNot(0));
        expect(recordedFlutterArguments().existsSync(), isFalse);
      });
    }

    for (final platforms in [
      ['--target-platform', 'android-arm64'],
      ['--target-platform=android-arm64'],
    ]) {
      test('build appbundle keeps the ABIs chosen with $platforms', () {
        expect(flutterArguments(['build', 'appbundle', ...platforms]), [
          'build',
          'appbundle',
          '--build-number',
          '4',
          ...platforms,
        ]);
      });
    }

    for (final recipe in ['build', 'fcm-build']) {
      for (final target in ['ios', 'ipa', 'macos']) {
        test(
          '$recipe $target checks the minimum versions of what it built',
          () {
            flutterArguments([recipe, target, '--release', '--no-codesign']);
            expect(dartArguments().readAsLinesSync(), [
              'tool/apple_minimum_versions.dart',
              '--flutter-build',
              target,
              '--release',
              '--no-codesign',
            ]);
          },
        );
      }

      test('$recipe apk checks no minimum versions', () {
        flutterArguments([recipe, 'apk', '--release']);
        expect(dartArguments().existsSync(), isFalse);
      });
    }

    test('build linux keeps the number in pubspec.yaml', () {
      expect(flutterArguments(['build', 'linux', '--release']), [
        'build',
        'linux',
        '--release',
      ]);
    });

    test('fcm-build counts the commits before enabling FCM', () {
      expect(
        flutterArguments([
          'fcm-build',
          'apk',
          '--release',
          '--target-platform',
          'android-arm64',
        ]),
        [
          'build',
          'apk',
          '--build-number',
          '4',
          '--release',
          '--target-platform',
          'android-arm64',
        ],
      );
    });
  });
}

/// The environment of the processes running git in tests, without the
/// user's and the system's git configuration, such as commit signing or
/// hooks, and with git's messages in English.
final _isolatedGit = {
  'GIT_CONFIG_GLOBAL': '/dev/null',
  'GIT_CONFIG_NOSYSTEM': '1',
  'LC_ALL': 'C',
};
