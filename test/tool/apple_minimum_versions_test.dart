// tool/apple_minimum_versions.dart checks built iOS and macOS apps on the
// Mac; here it reads Mach-O files and bundles made up to look like theirs.

import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../tool/apple_minimum_versions.dart';

const _arm64 = 0x0100000c;
const _x86_64 = 0x01000007;

int _packed(int major, int minor) => major << 16 | minor << 8;

/// A 64-bit Mach-O header with a segment command first and then the load
/// command naming the platform and minimum version.
Uint8List _thin(int cpuType, int platform, int major, int minor) {
  final data = ByteData(32 + 72 + 24);
  void put(int offset, int value) =>
      data.setUint32(offset, value, Endian.little);
  put(0, 0xfeedfacf);
  put(4, cpuType);
  put(12, 6);
  put(16, 2);
  put(20, 72 + 24);
  put(32, 0x19);
  put(36, 72);
  put(104, 0x32);
  put(108, 24);
  put(112, platform);
  put(116, _packed(major, minor));
  put(120, _packed(major, minor));
  return data.buffer.asUint8List();
}

/// A 64-bit Mach-O header whose only load command names no version.
Uint8List _unversioned(int cpuType) {
  final data = ByteData(32 + 72);
  void put(int offset, int value) =>
      data.setUint32(offset, value, Endian.little);
  put(0, 0xfeedfacf);
  put(4, cpuType);
  put(16, 1);
  put(20, 72);
  put(32, 0x19);
  put(36, 72);
  return data.buffer.asUint8List();
}

Uint8List _versionMin(int command, int major, int minor) {
  final data = ByteData(32 + 16);
  void put(int offset, int value) =>
      data.setUint32(offset, value, Endian.little);
  put(0, 0xfeedfacf);
  put(4, _arm64);
  put(16, 1);
  put(20, 16);
  put(32, command);
  put(36, 16);
  put(40, _packed(major, minor));
  return data.buffer.asUint8List();
}

Uint8List _fat(List<Uint8List> slices) {
  const alignment = 0x1000;
  final header = ByteData(8 + 20 * slices.length);
  header.setUint32(0, 0xcafebabe);
  header.setUint32(4, slices.length);
  final bytes = BytesBuilder()..add(Uint8List(alignment));
  for (final (index, slice) in slices.indexed) {
    final offset = bytes.length;
    header.setUint32(8 + index * 20 + 8, offset);
    header.setUint32(8 + index * 20 + 12, slice.length);
    bytes
      ..add(slice)
      ..add(Uint8List(alignment - slice.length % alignment));
  }
  final result = bytes.takeBytes();
  result.setRange(0, header.lengthInBytes, header.buffer.asUint8List());
  return result;
}

String _plist(Map<String, String> entries) =>
    '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
${[for (final MapEntry(:key, :value) in entries.entries) '\t<key>$key</key>\n\t<string>$value</string>'].join('\n')}
\t<key>UIDeviceFamily</key>
\t<array><integer>1</integer></array>
</dict>
</plist>
''';

void main() {
  group('machOSlices', () {
    test('reads the build version of a thin file', () {
      expect(
        machOSlices(_thin(_arm64, MachOSlice.iOS, 26, 0)).map((s) => '$s'),
        ['arm64 iOS 26.0'],
      );
    });

    test('reads every architecture of a universal file', () {
      expect(
        machOSlices(
          _fat([
            _thin(_x86_64, MachOSlice.macOS, 10, 15),
            _thin(_arm64, MachOSlice.macOS, 11, 0),
          ]),
        ).map((s) => '$s'),
        ['x86_64 macOS 10.15', 'arm64 macOS 11.0'],
      );
    });

    test('reads the older version commands', () {
      expect(machOSlices(_versionMin(0x24, 10, 13)).map((s) => '$s'), [
        'arm64 macOS 10.13',
      ]);
      expect(machOSlices(_versionMin(0x25, 12, 0)).map((s) => '$s'), [
        'arm64 iOS 12.0',
      ]);
    });

    test('reads an architecture without a version command', () {
      expect(
        machOSlices(
          _fat([_unversioned(_x86_64), _thin(_arm64, MachOSlice.iOS, 26, 0)]),
        ).map((s) => '$s'),
        ['x86_64 without a version', 'arm64 iOS 26.0'],
      );
    });

    test('refuses a truncated file as malformed', () {
      final whole = _thin(_arm64, MachOSlice.iOS, 26, 0);
      expect(
        () => machOSlices(Uint8List.sublistView(whole, 0, 110)),
        throwsA(
          isA<FormatException>().having(
            (error) => error.message,
            'message',
            'truncated Mach-O',
          ),
        ),
      );
      expect(
        () => machOSlices(
          Uint8List.sublistView(
            _fat([_thin(_arm64, MachOSlice.iOS, 26, 0)]),
            0,
            12,
          ),
        ),
        throwsFormatException,
      );
    });

    test('refuses what is not Mach-O', () {
      expect(
        () => machOSlices(Uint8List.fromList('#!/bin/sh\n'.codeUnits)),
        throwsFormatException,
      );
    });
  });

  group('checkApp', () {
    late Directory scratch;

    setUp(() {
      scratch = Directory.systemTemp.createTempSync('meteor-minos-test-');
    });
    tearDown(() => scratch.deleteSync(recursive: true));

    void bundle(
      String path, {
      required String plistPath,
      required String executablePath,
      required Map<String, String> plist,
      required Uint8List binary,
    }) {
      File('${scratch.path}/$path/$plistPath')
        ..createSync(recursive: true)
        ..writeAsStringSync(_plist(plist));
      File('${scratch.path}/$path/$executablePath')
        ..createSync(recursive: true)
        ..writeAsBytesSync(binary);
    }

    /// An iOS app built for 26.0 with a framework stating [frameworkPlist]
    /// and built for [frameworkBinary].
    Directory iOSApp(
      String frameworkPlist,
      Uint8List frameworkBinary, {
      String? extensionPlist,
      int platform = MachOSlice.iOS,
      Map<String, String> appPlist = const {'MinimumOSVersion': '26.0'},
    }) {
      bundle(
        'Runner.app',
        plistPath: 'Info.plist',
        executablePath: 'Runner',
        plist: {'CFBundleExecutable': 'Runner', ...appPlist},
        binary: _thin(_arm64, platform, 26, 0),
      );
      bundle(
        'Runner.app/Frameworks/hub.framework',
        plistPath: 'Info.plist',
        executablePath: 'hub',
        plist: {
          'CFBundleExecutable': 'hub',
          'MinimumOSVersion': frameworkPlist,
        },
        binary: frameworkBinary,
      );
      bundle(
        'Runner.app/PlugIns/ShareExtension.appex',
        plistPath: 'Info.plist',
        executablePath: 'ShareExtension',
        plist: {
          'CFBundleExecutable': 'ShareExtension',
          'MinimumOSVersion': extensionPlist ?? '26.0',
        },
        binary: _thin(_arm64, platform, 26, 0),
      );
      return Directory('${scratch.path}/Runner.app');
    }

    List<BundleReport> reports(Directory app, {bool simulator = false}) =>
        checkApp(
          app,
          readPlist: (path) => File(path).readAsStringSync(),
          simulator: simulator,
        );

    Map<String, List<String>> problems(
      Directory app, {
      bool simulator = false,
    }) => {
      for (final report in reports(app, simulator: simulator))
        report.describe(app.path).split(':').first: report.problems,
    };

    test('passes an app whose bundles are built for what they state', () {
      expect(problems(iOSApp('15.0', _thin(_arm64, MachOSlice.iOS, 15, 0))), {
        '.': isEmpty,
        'Frameworks/hub.framework': isEmpty,
        'PlugIns/ShareExtension.appex': isEmpty,
      });
    });

    test('fails a framework built for a later system than its Info.plist '
        'states, as App Store Connect does', () {
      expect(
        problems(iOSApp('15.0', _thin(_arm64, MachOSlice.iOS, 26, 0))),
        containsPair('Frameworks/hub.framework', [
          'arm64 built for 26.0, later than its Info.plist',
        ]),
      );
    });

    test('only notes a framework built for an earlier system than it '
        'states', () {
      final app = iOSApp('26.0', _thin(_arm64, MachOSlice.iOS, 15, 0));
      final framework = reports(
        app,
      ).singleWhere((report) => report.bundle.path.endsWith('hub.framework'));
      expect(framework.problems, isEmpty);
      expect(framework.notes, ['arm64 built for 15.0']);
      expect(
        framework.describe(app.path),
        'Frameworks/hub.framework: Info.plist 26.0, binary arm64 iOS 15.0: '
        'ok (arm64 built for 15.0)',
      );
    });

    test('fails an extension whose Info.plist differs from its binary', () {
      expect(
        problems(
          iOSApp(
            '15.0',
            _thin(_arm64, MachOSlice.iOS, 15, 0),
            extensionPlist: '25.0',
          ),
        ),
        containsPair('PlugIns/ShareExtension.appex', [
          'arm64 built for 26.0, later than its Info.plist',
        ]),
      );
    });

    test('fails an app that states no minimum version', () {
      expect(
        problems(
          iOSApp(
            '15.0',
            _thin(_arm64, MachOSlice.iOS, 27, 0),
            appPlist: const {},
          ),
        ),
        {
          '.': ['no MinimumOSVersion in Info.plist'],
          'Frameworks/hub.framework': [
            'arm64 built for 27.0, later than its Info.plist',
          ],
          'PlugIns/ShareExtension.appex': isEmpty,
        },
      );
    });

    test('fails an app whose minimum version is not a string', () {
      final app = iOSApp('15.0', _thin(_arm64, MachOSlice.iOS, 15, 0));
      final plist = File('${app.path}/Info.plist');
      plist.writeAsStringSync(
        plist.readAsStringSync().replaceFirst(
          '<string>26.0</string>',
          '<real>26.0</real>',
        ),
      );
      expect(problems(app)['.'], [
        'MinimumOSVersion in Info.plist is not a string',
      ]);
    });

    test('fails an architecture without a version command', () {
      expect(
        problems(
          iOSApp(
            '15.0',
            _fat([_unversioned(_x86_64), _thin(_arm64, MachOSlice.iOS, 15, 0)]),
          ),
        )['Frameworks/hub.framework'],
        ['x86_64 states no minimum version'],
      );
    });

    test('fails a framework without an architecture for the devices', () {
      expect(
        problems(
          iOSApp('15.0', _thin(_arm64, MachOSlice.iOSSimulator, 15, 0)),
        )['Frameworks/hub.framework'],
        ['no iOS architecture'],
      );
    });

    test('fails a simulator build with a framework only for devices', () {
      expect(
        problems(
          iOSApp(
            '15.0',
            _thin(_arm64, MachOSlice.iOS, 15, 0),
            platform: MachOSlice.iOSSimulator,
          ),
          simulator: true,
        ),
        {
          '.': isEmpty,
          'Frameworks/hub.framework': ['no iOS simulator architecture'],
          'PlugIns/ShareExtension.appex': isEmpty,
        },
      );
    });

    test('leaves simulator slices to the system the app requires', () {
      expect(
        problems(
          iOSApp(
            '13.0',
            _fat([
              _thin(_x86_64, MachOSlice.iOSSimulator, 13, 0),
              _thin(_arm64, MachOSlice.iOSSimulator, 14, 0),
            ]),
            platform: MachOSlice.iOSSimulator,
          ),
          simulator: true,
        ).values,
        everyElement(isEmpty),
      );
      expect(
        problems(
          iOSApp(
            '13.0',
            _thin(_arm64, MachOSlice.iOSSimulator, 27, 0),
            platform: MachOSlice.iOSSimulator,
          ),
          simulator: true,
        )['Frameworks/hub.framework'],
        ['arm64 needs a later system than the app (26.0)'],
      );
    });

    test('fails a macOS framework that needs a later system than the app, '
        'though its Info.plist states none', () {
      bundle(
        'Meteor.app',
        plistPath: 'Contents/Info.plist',
        executablePath: 'Contents/MacOS/Meteor',
        plist: {
          'CFBundleExecutable': 'Meteor',
          'LSMinimumSystemVersion': '26.0',
        },
        binary: _fat([
          _thin(_x86_64, MachOSlice.macOS, 26, 0),
          _thin(_arm64, MachOSlice.macOS, 26, 0),
        ]),
      );
      for (final (name, major) in [('hub', 13), ('later', 27)]) {
        bundle(
          'Meteor.app/Contents/Frameworks/$name.framework',
          plistPath: 'Versions/A/Resources/Info.plist',
          executablePath: 'Versions/A/$name',
          plist: {'CFBundleExecutable': name},
          binary: _thin(_arm64, MachOSlice.macOS, major, 0),
        );
        final framework =
            '${scratch.path}/Meteor.app/Contents/Frameworks/'
            '$name.framework';
        Link('$framework/Versions/Current').createSync('A');
        Link('$framework/Resources').createSync('Versions/Current/Resources');
        Link('$framework/$name').createSync('Versions/Current/$name');
      }

      expect(problems(Directory('${scratch.path}/Meteor.app')), {
        '.': isEmpty,
        'Contents/Frameworks/hub.framework': isEmpty,
        'Contents/Frameworks/later.framework': [
          'arm64 needs a later system than the app (26.0)',
        ],
      });
    });

    test('fails a bundle whose binary it cannot read', () {
      final app = iOSApp('15.0', _thin(_arm64, MachOSlice.iOS, 15, 0));
      File('${app.path}/Frameworks/hub.framework/hub').deleteSync();
      expect(problems(app)['Frameworks/hub.framework'], [
        'no ${app.path}/Frameworks/hub.framework/hub',
      ]);
    });

    test('fails a truncated binary and goes on with the other bundles', () {
      final app = iOSApp(
        '15.0',
        Uint8List.sublistView(_thin(_arm64, MachOSlice.iOS, 15, 0), 0, 110),
        extensionPlist: '25.0',
      );
      expect(problems(app), {
        '.': isEmpty,
        'Frameworks/hub.framework': ['truncated Mach-O'],
        'PlugIns/ShareExtension.appex': [
          'arm64 built for 26.0, later than its Info.plist',
        ],
      });
    });

    test('fails a malformed Info.plist and goes on with the other bundles', () {
      final app = iOSApp(
        '15.0',
        _thin(_arm64, MachOSlice.iOS, 15, 0),
        extensionPlist: '25.0',
      );
      File('${app.path}/Frameworks/hub.framework/Info.plist')
          .writeAsStringSync('<plist><dict><key>MinimumOSVersion</key>');
      File('${app.path}/Frameworks/Other.framework/Info.plist')
          .createSync(recursive: true);
      File('${app.path}/Frameworks/Other.framework/Info.plist')
          .writeAsStringSync('<plist><array/></plist>');
      final found = problems(app);
      expect(found['Frameworks/hub.framework'], hasLength(1));
      expect(found['Frameworks/Other.framework'], [
        'no dictionary in Info.plist',
      ]);
      expect(found['PlugIns/ShareExtension.appex'], [
        'arm64 built for 26.0, later than its Info.plist',
      ]);
    });

    test('fails loose libraries, nested apps and XPC services that need a '
        'later system than the app, whatever they state', () {
      final app = iOSApp('15.0', _thin(_arm64, MachOSlice.iOS, 15, 0));
      File('${app.path}/Frameworks/libearlier.dylib')
          .writeAsBytesSync(_thin(_arm64, MachOSlice.iOS, 15, 0));
      File('${app.path}/Frameworks/liblater.dylib')
          .writeAsBytesSync(_thin(_arm64, MachOSlice.iOS, 27, 0));
      File('${app.path}/Runner.debug.dylib')
          .writeAsBytesSync(_fat([_unversioned(_arm64)]));
      for (final (path, major) in [
        ('Watch/Earlier.app', 15),
        ('Watch/Later.app', 27),
        ('XPCServices/Later.xpc', 27),
      ]) {
        final name = path.split('/').last.split('.').first;
        bundle(
          'Runner.app/$path',
          plistPath: 'Info.plist',
          executablePath: name,
          plist: {'CFBundleExecutable': name, 'MinimumOSVersion': '13.0'},
          binary: _thin(_arm64, MachOSlice.iOS, major, 0),
        );
      }
      const later = ['arm64 needs a later system than the app (26.0)'];
      expect(problems(app), {
        '.': isEmpty,
        'Frameworks/hub.framework': isEmpty,
        'Frameworks/libearlier.dylib': isEmpty,
        'Frameworks/liblater.dylib': later,
        'Runner.debug.dylib': ['arm64 states no minimum version'],
        'PlugIns/ShareExtension.appex': isEmpty,
        'Watch/Earlier.app': isEmpty,
        'Watch/Later.app': later,
        'XPCServices/Later.xpc': later,
      });
    });
  });

  group('the command', () {
    late Directory scratch;

    setUp(() {
      scratch = Directory.systemTemp.createTempSync('meteor-minos-test-');
    });
    tearDown(() => scratch.deleteSync(recursive: true));

    /// An iOS app at [path] in [scratch] whose framework states [frameworkPlist]
    /// and is built for 15.0.
    void app(String path, {String frameworkPlist = '15.0'}) {
      for (final (bundlePath, name, stated, major) in [
        (path, 'Runner', '26.0', 26),
        ('$path/Frameworks/hub.framework', 'hub', frameworkPlist, 15),
      ]) {
        File('${scratch.path}/$bundlePath/Info.plist')
          ..createSync(recursive: true)
          ..writeAsStringSync(
            _plist({'CFBundleExecutable': name, 'MinimumOSVersion': stated}),
          );
        File('${scratch.path}/$bundlePath/$name')
            .writeAsBytesSync(_thin(_arm64, MachOSlice.iOS, major, 0));
      }
    }

    Future<(int, String, String)> run(List<String> arguments) async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await checkMinimumVersions(arguments, out: out, err: err);
      return (code, '$out', '$err');
    }

    Future<String> found(String path) async {
      final unpacked = Directory('${scratch.path}/unpacked')..createSync();
      try {
        return (await findApp(path, unpacked)).path.split('/').last;
      } finally {
        unpacked.deleteSync(recursive: true);
      }
    }

    test('finds the app in an archive', () async {
      app('Runner.xcarchive/Products/Applications/Runner.app');
      expect(await found('${scratch.path}/Runner.xcarchive'), 'Runner.app');
    });

    test('finds the app in an IPA', () async {
      app('Payload/Runner.app');
      final zip = Process.runSync('zip', [
        '-qry',
        'Runner.ipa',
        'Payload',
      ], workingDirectory: scratch.path);
      expect(zip.exitCode, 0, reason: '${zip.stderr}');
      Directory('${scratch.path}/Payload').deleteSync(recursive: true);

      expect(await found('${scratch.path}/Runner.ipa'), 'Runner.app');
      final (code, out, _) = await run(['${scratch.path}/Runner.ipa']);
      expect(code, 0);
      expect(out, contains('Frameworks/hub.framework: Info.plist 15.0'));
    });

    test('finds the app among build products', () async {
      app('Release/Meteor.app');
      Directory('${scratch.path}/Release/Meteor.swiftmodule').createSync();
      expect(await found('${scratch.path}/Release'), 'Meteor.app');
    });

    test('refuses a directory without exactly one app', () async {
      Directory('${scratch.path}/Release').createSync();
      await expectLater(
        found('${scratch.path}/Release'),
        throwsA(isA<AppNotFound>().having((e) => e.found, 'found', 0)),
      );
      await expectLater(
        found('${scratch.path}/Missing.xcarchive'),
        throwsA(isA<AppNotFound>().having((e) => e.found, 'found', 0)),
      );
      app('Release/Meteor.app');
      app('Release/Other.app');
      await expectLater(
        found('${scratch.path}/Release'),
        throwsA(isA<AppNotFound>().having((e) => e.found, 'found', 2)),
      );
      final (code, _, err) = await run(['${scratch.path}/Release']);
      expect(code, 1);
      expect(err, contains('found 2'));
    });

    test('exits with 0 when the versions match and 1 when not', () async {
      app('Good.app');
      app('Bad.app', frameworkPlist: '13.0');
      expect((await run(['${scratch.path}/Good.app'])).$1, 0);
      final (code, out, err) = await run(['${scratch.path}/Bad.app']);
      expect(code, 1);
      expect(out, contains('arm64 built for 15.0, later than its Info.plist'));
      expect(err, contains('minimum system versions do not match'));
    });

    test('exits with 1 on a malformed binary', () async {
      app('Bad.app');
      File('${scratch.path}/Bad.app/Frameworks/hub.framework/hub')
          .writeAsBytesSync(Uint8List(16));
      expect((await run(['${scratch.path}/Bad.app'])).$1, 1);
    });

    test('refuses wrong arguments', () async {
      expect((await run([])).$1, 64);
      expect((await run(['--release'])).$1, 64);
    });

    test('checks nothing after flutter build --config-only', () async {
      final (code, out, _) = await run([
        '--flutter-build',
        'ipa',
        '--release',
        '--config-only',
      ]);
      expect(code, 0);
      expect(out, contains('--config-only'));
    });
  });

  test('finds what flutter build left', () {
    expect(
      flutterBuildOutput('ios', ['--release', '--no-codesign']),
      'build/ios/iphoneos/Runner.app',
    );
    expect(
      flutterBuildOutput('ios', ['--debug', '--simulator']),
      'build/ios/iphonesimulator/Runner.app',
    );
    expect(
      flutterBuildOutput('ipa', ['--release']),
      'build/ios/archive/Runner.xcarchive',
    );
    expect(
      flutterBuildOutput('macos', []),
      'build/macos/Build/Products/Release',
    );
    expect(
      flutterBuildOutput('macos', ['--debug']),
      'build/macos/Build/Products/Debug',
    );
    expect(
      flutterBuildOutput('macos', ['--profile']),
      'build/macos/Build/Products/Profile',
    );
    expect(() => flutterBuildOutput('apk', []), throwsArgumentError);
  });
}
