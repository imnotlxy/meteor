import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'support/platform_channel_scan.dart';

/// A channel the Dart side calls that no runner or plugin registers only
/// fails at run time, with a MissingPluginException on the one platform that
/// should have answered, and unit tests mock channels by name, so they pass
/// either way. This checks every build target of the app and of each plugin
/// against the channels it is meant to answer.
void main() {
  const prefix = 'cc.lxy.meteor/';
  const android = Target.android;
  const ios = Target.ios;
  const macos = Target.macos;
  const linux = Target.linux;
  const windows = Target.windows;

  /// Which targets register each channel, keyed by package. A channel on
  /// [macos] is also on [Target.macosPerf], which adds only perf_window.
  const manifest = <String, Map<String, Set<Target>>>{
    '.': {
      'system_links': {android, ios, macos, linux, windows},
      'shared_content': {android},
      'night_mode': {android},
      'share_extension': {ios, macos},
      'window_attention': {linux, macos, windows},
      'darwin_platform': {ios, macos},
      'trackpad': {macos},
      'call_panel': {macos},
      'call_audio': {ios},
      'window_frame': {linux},
      'notification_activation': {linux},
      'taskbar_badge': {windows},
      'window': {windows},
      'toast_history': {windows},
      'perf_window': {Target.macosPerf},
    },
    'packages/meteor_app_lock': {
      'app_lock': {android, ios, macos, windows},
    },
    'packages/meteor_files': {
      'file_exporter': {android, ios},
      'image_clipboard': {linux, android, ios},
      'attachment_transfer': {linux, android, ios},
      'browser_sign_in': {android, ios},
    },
    'packages/meteor_media': {
      'video_metadata': {android, ios, macos, windows},
      'image_saver': {android, ios},
      'camera': {ios},
      'qr_camera': {android, ios, macos, windows},
      'chat_sounds': {android, ios, macos},
    },
    'packages/meteor_screen_share': {
      'screen_share': {macos},
      'screen_sources': {windows},
    },
    'packages/meteor_speech': {
      'audio_transcription': {ios, macos},
    },
    'packages/meteor_unifiedpush': {
      'unifiedpush': {android},
      'unifiedpush/events': {android},
      'unifiedpush/background': {android},
    },
    'packages/meteor_telecom': {
      'telecom': {android},
    },
  };

  bool isOn(Set<Target> targets, Target target) =>
      targets.contains(target) ||
      (target == Target.macosPerf && targets.contains(macos));

  /// Every way the package at [root] disagrees with [manifest], one line
  /// each, such as "camera: missing on ios".
  List<String> problemsOf(
    String root, {
    Map<String, String> overrides = const {},
  }) {
    final channels = scanPackage(root, overrides: overrides);
    final expected = manifest[root] ?? const {};
    String name(String suffix) => '$prefix$suffix';
    final problems = <String>[
      for (final suffix in expected.keys)
        if (!channels.dart.contains(name(suffix)))
          '$suffix: not called from Dart',
      for (final called in channels.dart)
        if (!expected.keys.map(name).contains(called))
          '$called: called from Dart but not in the manifest',
    ];
    for (final target in Target.values) {
      final registered = channels.nativeOn(target);
      for (final MapEntry(key: suffix, value: targets) in expected.entries) {
        if (isOn(targets, target) && !registered.contains(name(suffix))) {
          problems.add('$suffix: missing on ${target.name}');
        }
      }
      for (final found in registered) {
        final suffix = found.startsWith(prefix)
            ? found.substring(prefix.length)
            : null;
        final targets = expected[suffix];
        if (targets == null || !isOn(targets, target)) {
          problems.add('$found: unexpected on ${target.name}');
        }
      }
    }
    return problems;
  }

  final roots = [
    '.',
    ...Directory('packages')
        .listSync()
        .whereType<Directory>()
        .map((dir) => dir.path)
        .where((path) => File('$path/pubspec.yaml').existsSync()),
  ];

  for (final root in roots) {
    test('${root == '.' ? 'the app' : root} registers its channels on '
        'exactly the targets that call them', () {
      expect(problemsOf(root), isEmpty);
    });
  }

  test('every package with channels is in the manifest', () {
    for (final root in roots) {
      final channels = scanPackage(root);
      final registered = Target.values.expand(channels.nativeOn);
      if (channels.dart.isNotEmpty || registered.isNotEmpty) {
        expect(manifest.keys, contains(root));
      }
    }
  });

  group('the scan', () {
    const mediaPlugin =
        'packages/meteor_media/darwin/meteor_media/Sources/meteor_media/'
        'MeteorMediaPlugin.swift';
    const macosWindow = 'macos/Runner/MainFlutterWindow.swift';

    String edited(String path, String from, String to) {
      final source = File(path).readAsStringSync();
      expect(source, contains(from), reason: path);
      return source.replaceFirst(from, to);
    }

    test('reads names from constructions, not from comments', () {
      final misnamed = edited(
        mediaPlugin,
        'name: "cc.lxy.meteor/camera"',
        'name: "cc.lxy.other/camera"',
      );
      expect(misnamed, contains('`cc.lxy.meteor/camera`'));
      expect(
        problemsOf('packages/meteor_media', overrides: {mediaPlugin: misnamed}),
        unorderedEquals([
          'camera: missing on ios',
          'cc.lxy.other/camera: unexpected on ios',
        ]),
      );
    });

    test('ignores a construction that is commented out', () {
      expect(
        channelNamesIn(
          '// FlutterMethodChannel(name: "cc.lxy.meteor/x", '
              'binaryMessenger: m)\n'
              '/* FlutterMethodChannel(name: "cc.lxy.meteor/y", '
              'binaryMessenger: m) */',
          Language.swift,
          'test.swift',
        ),
        isEmpty,
      );
    });

    test('resolves constants declared beside the construction', () {
      expect(
        channelNamesIn(
          'constexpr char kChannelName[] = "cc.lxy.meteor/a";\n'
              'fl_method_channel_new(messenger, kChannelName, codec);',
          Language.c,
          'test.cc',
        ),
        {'cc.lxy.meteor/a'},
      );
      expect(
        channelNamesIn(
          'companion object { const val CHANNEL = "cc.lxy.meteor/b" }\n'
              'MethodChannel(messenger, CHANNEL)',
          Language.kotlin,
          'Test.kt',
        ),
        {'cc.lxy.meteor/b'},
      );
    });

    test('fails on a name it cannot resolve', () {
      for (final (source, language) in [
        ('MethodChannel("cc.lxy.meteor/" + suffix)', Language.dart),
        ('MethodChannel(channelName)', Language.dart),
        ('MethodChannel(m, "cc.lxy.meteor/\$suffix")', Language.kotlin),
        (
          'let name = "cc.lxy.meteor/a"\nlet name = "cc.lxy.meteor/b"\n'
              'FlutterMethodChannel(name: name, binaryMessenger: m)',
          Language.swift,
        ),
      ]) {
        expect(
          () => channelNamesIn(source, language, 'test'),
          throwsA(isA<ChannelScanException>()),
          reason: source,
        );
      }
    });

    test('fails on a registration in a real file it cannot resolve', () {
      final computed = edited(
        mediaPlugin,
        'name: "cc.lxy.meteor/camera"',
        'name: "cc.lxy.meteor/" + "camera"',
      );
      expect(
        () => problemsOf(
          'packages/meteor_media',
          overrides: {mediaPlugin: computed},
        ),
        throwsA(isA<ChannelScanException>()),
      );
    });

    test('notices a registration missing on macOS only', () {
      final withoutDarwinPlatform =
          edited(
            macosWindow,
            '    configureDarwinPlatformChannel(flutterViewController: '
                'flutterViewController)\n',
            '',
          ).replaceFirst(
            RegExp(
              r'  private func configureDarwinPlatformChannel\(.*?\n  }\n',
              dotAll: true,
            ),
            '',
          );
      expect(
        problemsOf('.', overrides: {macosWindow: withoutDarwinPlatform}),
        unorderedEquals([
          'darwin_platform: missing on macos',
          'darwin_platform: missing on macosPerf',
        ]),
      );
    });

    test('keeps perf_window to the METEOR_PERF build', () {
      final unguarded = edited(
        macosWindow,
        '  #if METEOR_PERF\n    /// Lets tool/perf',
        '  #if os(macOS)\n    /// Lets tool/perf',
      );
      expect(problemsOf('.', overrides: {macosWindow: unguarded}), [
        'cc.lxy.meteor/perf_window: unexpected on macos',
      ]);

      final withoutPerfWindow = edited(
        macosWindow,
        'name: "cc.lxy.meteor/perf_window"',
        'name: "cc.lxy.meteor/darwin_platform"',
      );
      expect(problemsOf('.', overrides: {macosWindow: withoutPerfWindow}), [
        'perf_window: missing on macosPerf',
      ]);
    });

    test('fails on a C or C++ registration behind a build condition', () {
      expect(
        () => checkedC(
          '#ifdef GDK_WINDOWING_X11\n'
              'fl_method_channel_new(messenger, kChannelName, codec);\n'
              '#endif\n',
          'test.cc',
        ),
        throwsA(isA<ChannelScanException>()),
      );
    });

    test('fails on a Swift build condition it does not know', () {
      expect(
        () => activeSwift('#if DEBUG\n#endif\n', Target.ios, 'test.swift'),
        throwsA(isA<ChannelScanException>()),
      );
    });
  });
}
