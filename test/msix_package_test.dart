import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../tool/msix.dart';

void main() {
  group('msixVersion', () {
    test('leaves the fourth part to the Microsoft Store', () {
      expect(msixVersion('name: a\nversion: 1.2.3+4\n'), '1.2.3.0');
      expect(msixVersion('version: 1.2.3\n'), '1.2.3.0');
    });

    test('rejects versions a package cannot carry', () {
      expect(
        () => msixVersion('version: 1.2.3-dev.1\n'),
        throwsFormatException,
      );
      expect(() => msixVersion('version: 1.2.65536\n'), throwsFormatException);
    });

    test('accepts the version of this app', () {
      expect(
        msixVersion(File('pubspec.yaml').readAsStringSync()),
        matches(RegExp(r'^\d+\.\d+\.\d+\.\d+$')),
      );
    });
  });

  test('signing always asks for an RFC 3161 timestamp', () {
    final arguments = signingArguments(
      thumbprint: 'ABC',
      timestampUrl: 'http://timestamp.example',
      package: 'meteor.msix',
    );

    expect(arguments.join(' '), contains('/tr http://timestamp.example'));
    expect(arguments.join(' '), contains('/td SHA256'));
    expect(arguments.last, 'meteor.msix');
  });

  group('runTool', () {
    test('keeps the arguments out of a launch failure', () async {
      final failure = await runTool('/nonexistent/signtool.exe', [
        '/p',
        'secret-password',
      ]).then<Object?>((_) => null, onError: (Object error) => error);

      expect(failure, isA<ToolFailure>());
      expect('$failure', contains('signtool.exe could not start'));
      expect('$failure', isNot(contains('secret-password')));
    });

    test('reports a failed exit without the arguments', () async {
      final failure = await runTool('git', [
        '--no-such-option=secret-password',
      ]).then<Object?>((_) => null, onError: (Object error) => error);

      expect('$failure', startsWith('git failed with exit code'));
      expect('$failure', isNot(contains('secret-password')));
    });
  });

  group('Visual C++ runtime', () {
    test('comes from the instance the build used', () {
      expect(
        visualStudioOfBuild(
          'CMAKE_GENERATOR:INTERNAL=Visual Studio 17 2022\r\n'
          'CMAKE_GENERATOR_INSTANCE:INTERNAL=C:/VS/BuildTools\r\n',
        ),
        'C:/VS/BuildTools',
      );
    });

    test('a cache without an instance fails with the reason', () {
      expect(
        () => visualStudioOfBuild('CMAKE_GENERATOR:INTERNAL=Ninja\n'),
        throwsA(isA<ToolFailure>()),
      );
    });

    late Directory visualStudio;

    setUp(() {
      visualStudio = Directory.systemTemp.createTempSync('msix-vs');
      addTearDown(() => visualStudio.deleteSync(recursive: true));
    });

    void installRedist(String architecture) {
      File(
          '${visualStudio.path}/VC/Auxiliary/Build/'
          'Microsoft.VCRedistVersion.default.txt',
        )
        ..createSync(recursive: true)
        ..writeAsStringSync('14.44.35112\r\n');
      Directory(
        '${visualStudio.path}/VC/Redist/MSVC/14.44.35112/$architecture/'
        'Microsoft.VC143.CRT',
      ).createSync(recursive: true);
      Directory(
        '${visualStudio.path}/VC/Redist/MSVC/14.44.35112/$architecture/'
        'Microsoft.VC143.OPENMP',
      ).createSync(recursive: true);
    }

    test('is found for the target architecture', () {
      installRedist('arm64');
      expect(
        cppRuntimeDirectory(visualStudio.path, 'arm64').path,
        matches(RegExp(r'arm64[/\\]Microsoft\.VC143\.CRT$')),
      );
    });

    test('fails clearly if that architecture is missing', () {
      installRedist('arm64');
      expect(
        () => cppRuntimeDirectory(visualStudio.path, 'x64'),
        throwsA(
          isA<ToolFailure>().having(
            (failure) => failure.message,
            'message',
            contains('x64'),
          ),
        ),
      );
    });

    test('fails clearly without any C++ files', () {
      expect(
        () => cppRuntimeDirectory(visualStudio.path, 'arm64'),
        throwsA(isA<ToolFailure>()),
      );
    });
  });

  group('manifest template', () {
    final template = File('windows/packaging/AppxManifest.xml');

    test('leaves no placeholder behind and escapes the publisher', () {
      final manifest = renderManifest(
        template.readAsStringSync(),
        version: '1.2.3.4',
        publisher: 'CN=A & B, O="C"',
        architecture: 'arm64',
      );
      expect(manifest, isNot(contains('{{')));
      expect(manifest, contains('Publisher="CN=A &amp; B, O=&quot;C&quot;"'));
      expect(manifest, contains('Version="1.2.3.4"'));
      expect(manifest, contains('ProcessorArchitecture="arm64"'));
    });

    test('excludes Windows versions that copy AppData writes', () {
      expect(
        template.readAsStringSync(),
        contains('MinVersion="10.0.18362.0"'),
      );
    });

    test('activates toasts through the GUID the app registers', () {
      final guid = RegExp(r"_windowsGuid = '([0-9a-f-]+)'").firstMatch(
        File('lib/services/notification_service.dart').readAsStringSync(),
      )![1]!;
      final manifest = template.readAsStringSync();
      expect(manifest, contains('ToastActivatorCLSID="$guid"'));
      expect(manifest, contains('<com:Class Id="$guid"'));
    });

    test('lets calls ask for the microphone and the camera', () {
      final manifest = template.readAsStringSync();
      expect(manifest, contains('<DeviceCapability Name="microphone"/>'));
      expect(manifest, contains('<DeviceCapability Name="webcam"/>'));
      // The schema wants device capabilities after all others.
      expect(
        manifest.indexOf('<DeviceCapability'),
        greaterThan(manifest.indexOf('<rescap:Capability')),
      );
    });
  });
}
