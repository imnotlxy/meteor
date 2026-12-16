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
  const linux = Target.linux;

  /// Which targets register each channel, keyed by package.
  const manifest = <String, Map<String, Set<Target>>>{
    '.': {
      'system_links': {android, linux},
      'shared_content': {android},
      'night_mode': {android},
      'window_attention': {linux},
      'window_frame': {linux},
      'notification_activation': {linux},
    },
    'packages/meteor_app_lock': {
      'app_lock': {android},
    },
    'packages/meteor_files': {
      'file_exporter': {android},
      'image_clipboard': {linux, android},
      'attachment_transfer': {linux, android},
      'browser_sign_in': {android},
    },
    'packages/meteor_media': {
      'video_metadata': {android},
      'image_saver': {android},
      'qr_camera': {android},
      'chat_sounds': {android},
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

  bool isOn(Set<Target> targets, Target target) => targets.contains(target);

  /// Every way the package at [root] disagrees with [manifest], one line
  /// each, such as "qr_camera: missing on android".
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
        'packages/meteor_media/android/src/main/kotlin/cc/lxy/meteor/media/'
        'MeteorMediaPlugin.kt';
    const linuxSystemLinks = 'linux/runner/system_links.cc';

    String edited(String path, String from, String to) {
      final source = File(path).readAsStringSync();
      expect(source, contains(from), reason: path);
      return source.replaceFirst(from, to);
    }

    test('reads names from constructions, not from comments', () {
      final misnamed = edited(
        mediaPlugin,
        '"cc.lxy.meteor/image_saver"',
        '"cc.lxy.other/image_saver"',
      );
      expect(misnamed, contains('`cc.lxy.meteor/image_saver`'));
      expect(
        problemsOf('packages/meteor_media', overrides: {mediaPlugin: misnamed}),
        unorderedEquals([
          'image_saver: missing on android',
          'cc.lxy.other/image_saver: unexpected on android',
        ]),
      );
    });

    test('ignores a construction that is commented out', () {
      expect(
        channelNamesIn(
          '// MethodChannel(messenger, "cc.lxy.meteor/x")\n'
              '/* MethodChannel(messenger, "cc.lxy.meteor/y") */',
          Language.kotlin,
          'Test.kt',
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
          'val name = "cc.lxy.meteor/a"\nval name = "cc.lxy.meteor/b"\n'
              'MethodChannel(m, name)',
          Language.kotlin,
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
        '"cc.lxy.meteor/image_saver"',
        '"cc.lxy.meteor/" + "image_saver"',
      );
      expect(
        () => problemsOf(
          'packages/meteor_media',
          overrides: {mediaPlugin: computed},
        ),
        throwsA(isA<ChannelScanException>()),
      );
    });

    test('notices a registration missing on Linux only', () {
      final misnamed = edited(
        linuxSystemLinks,
        '"cc.lxy.meteor/system_links"',
        '"cc.lxy.other/system_links"',
      );
      expect(
        problemsOf('.', overrides: {linuxSystemLinks: misnamed}),
        unorderedEquals([
          'system_links: missing on linux',
          'cc.lxy.other/system_links: unexpected on linux',
        ]),
      );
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
  });
}
