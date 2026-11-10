import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:meteor_cargo/src/cargo_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('rustTarget', () {
    late Directory output;
    setUpAll(() => output = Directory.systemTemp.createTempSync('cargo_test'));
    tearDownAll(() => output.deleteSync(recursive: true));

    CodeConfig config(
      OS os,
      Architecture architecture, {
      IOSSdk iOSSdk = IOSSdk.iPhoneOS,
    }) {
      final builder = BuildInputBuilder()
        ..setupShared(
          packageName: 'app',
          packageRoot: Uri.directory('/app'),
          outputFile: output.uri.resolve('output.json'),
          outputDirectoryShared: output.uri.resolve('shared/'),
        )
        ..config.setupBuild(linkingEnabled: false)
        ..addExtension(
          CodeAssetExtension(
            targetOS: os,
            targetArchitecture: architecture,
            linkModePreference: LinkModePreference.dynamic,
            iOS: os == OS.iOS
                ? IOSCodeConfig(
                    targetSdk: iOSSdk,
                    deploymentVersion: AppleVersion(13),
                  )
                : null,
            macOS: os == OS.macOS
                ? MacOSCodeConfig(deploymentVersion: AppleVersion(10))
                : null,
            android: os == OS.android
                ? AndroidCodeConfig(targetNdkApi: 24)
                : null,
          ),
        );
      return builder.build().config.code;
    }

    test('maps Flutter targets to Rust triples', () {
      expect(
        rustTarget(config(OS.android, Architecture.arm64)),
        'aarch64-linux-android',
      );
      expect(
        rustTarget(config(OS.android, Architecture.arm)),
        'armv7-linux-androideabi',
      );
      expect(
        rustTarget(config(OS.iOS, Architecture.arm64)),
        'aarch64-apple-ios',
      );
      expect(
        rustTarget(
          config(OS.iOS, Architecture.arm64, iOSSdk: IOSSdk.iPhoneSimulator),
        ),
        'aarch64-apple-ios-sim',
      );
      expect(
        rustTarget(config(OS.macOS, Architecture.arm64)),
        'aarch64-apple-darwin',
      );
      expect(
        rustTarget(config(OS.linux, Architecture.riscv64)),
        'riscv64gc-unknown-linux-gnu',
      );
      expect(
        rustTarget(config(OS.windows, Architecture.x64)),
        'x86_64-pc-windows-msvc',
      );
      expect(
        rustTarget(config(OS.android, Architecture.x64)),
        'x86_64-linux-android',
      );
      expect(
        rustTarget(
          config(OS.iOS, Architecture.x64, iOSSdk: IOSSdk.iPhoneSimulator),
        ),
        'x86_64-apple-ios',
      );
      expect(
        rustTarget(config(OS.windows, Architecture.arm64)),
        'aarch64-pc-windows-msvc',
      );
    });

    test('rejects targets Rust cannot build for', () {
      expect(
        () => rustTarget(config(OS.iOS, Architecture.x64)),
        throwsUnsupportedError,
      );
    });
  });

  group('cargoConfigurationFiles', () {
    test('lists every directory up to the root, then the cargo home', () {
      expect(
        cargoConfigurationFiles(
          workingDirectory: Uri.directory('/ws/native/hub'),
          cargoHome: Uri.directory('/home/u/.cargo'),
        ),
        [
          for (final directory in [
            '/ws/native/hub/.cargo/',
            '/ws/native/.cargo/',
            '/ws/.cargo/',
            '/.cargo/',
            '/home/u/.cargo/',
          ]) ...[
            Uri.file('${directory}config'),
            Uri.file('${directory}config.toml'),
          ],
        ],
      );
    });

    test('lists a cargo home among the ancestors once', () {
      final files = cargoConfigurationFiles(
        workingDirectory: Uri.directory('/home/u/ws'),
        cargoHome: Uri.directory('/home/u/.cargo'),
      );
      expect(files, hasLength(8));
      expect(files.toSet(), hasLength(8));
    });
  });

  group(
    'CargoLibrary.build',
    () {
      late Directory temp;
      late Uri workspace;
      late Uri log;
      late Uri sysroot;

      setUp(() {
        temp = Directory.systemTemp.createTempSync('cargo_build_test');
        final root = Uri.directory(temp.resolveSymbolicLinksSync());
        workspace = root.resolve('ws/');
        log = root.resolve('log/');
        sysroot = root.resolve('sysroot/');
        for (final file in [
          'Cargo.toml',
          'Cargo.lock',
          'native/hub/Cargo.toml',
          'native/hub/src/lib.rs',
        ]) {
          File.fromUri(workspace.resolve(file)).createSync(recursive: true);
        }
        Directory.fromUri(log).createSync();
        Directory.fromUri(sysroot).createSync();
      });
      tearDown(() => temp.deleteSync(recursive: true));

      CargoLibrary library({
        List<Map<String, Object?>>? packages,
        Map<String, String> environment = const {},
      }) {
        final metadata = jsonEncode({
          'workspace_root': workspace.resolve('.').toFilePath(),
          'target_directory': workspace.resolve('target').toFilePath(),
          'packages':
              packages ??
              [
                {
                  'name': 'hub',
                  'manifest_path': workspace
                      .resolve('native/hub/Cargo.toml')
                      .toFilePath(),
                  'targets': [
                    {
                      'kind': ['lib'],
                      'name': 'hub',
                    },
                  ],
                },
              ],
        });
        File.fromUri(log.resolve('metadata.json')).writeAsStringSync(metadata);
        final logPath = log.toFilePath();
        final source = workspace.resolve('native/hub/src/lib.rs').toFilePath();
        final cargo = File.fromUri(log.resolve('cargo'))
          ..writeAsStringSync('''#!/bin/sh
if [ "\$1" = metadata ]; then
  cat '${logPath}metadata.json'
  exit
fi
printf '%s\\n' "\$@" > '${logPath}arguments'
env > '${logPath}environment'
if [ -e '${logPath}fail' ]; then
  echo 'error: cannot build' >&2
  exit 101
fi
library='${workspace.toFilePath()}target/debug/'\$(cat '${logPath}file-name')
mkdir -p "\$(dirname "\$library")"
echo binary > "\$library"
echo "\$library: $source" > "\${library%.*}.d"
echo 'Compiling hub'
echo '{"reason":"compiler-artifact","target":{"crate_types":["cdylib"]},"filenames":["'"\$library"'"]}'
''');
        final rustc = File.fromUri(log.resolve('rustc'))
          ..writeAsStringSync('''#!/bin/sh
case "\$1" in
  -vV) echo 'host: aarch64-unknown-linux-gnu' ;;
  --print) echo '${sysroot.toFilePath()}' ;;
esac
''');
        Process.runSync('chmod', ['+x', cargo.path, rustc.path]);
        return CargoLibrary(
          crateDirectory: 'native/hub',
          assetName: 'hub',
          environment: environment,
          cargo: cargo.path,
          rustc: rustc.path,
        );
      }

      BuildInput input(
        OS os,
        Architecture architecture, {
        CCompilerConfig? cCompiler,
        IOSSdk iOSSdk = IOSSdk.iPhoneOS,
        AppleVersion? deploymentVersion,
        Map<String, Object?> userDefines = const {},
      }) {
        deploymentVersion ??= AppleVersion(13, minor: 3);
        final output = temp.uri.resolve('output/');
        final builder = BuildInputBuilder()
          ..setupShared(
            packageName: 'app',
            packageRoot: workspace,
            outputFile: output.resolve('output.json'),
            outputDirectoryShared: output.resolve('shared/'),
            userDefines: PackageUserDefines(
              workspacePubspec: PackageUserDefinesSource(
                defines: userDefines,
                basePath: workspace,
              ),
            ),
          )
          ..config.setupBuild(linkingEnabled: false)
          ..addExtension(
            CodeAssetExtension(
              targetOS: os,
              targetArchitecture: architecture,
              linkModePreference: LinkModePreference.dynamic,
              cCompiler: cCompiler,
              iOS: os == OS.iOS
                  ? IOSCodeConfig(
                      targetSdk: iOSSdk,
                      deploymentVersion: deploymentVersion,
                    )
                  : null,
              macOS: os == OS.macOS
                  ? MacOSCodeConfig(deploymentVersion: deploymentVersion)
                  : null,
              android: os == OS.android
                  ? AndroidCodeConfig(targetNdkApi: 24)
                  : null,
            ),
          );
        File.fromUri(log.resolve('file-name'))
            .writeAsStringSync(os.dylibFileName('hub'));
        return builder.build();
      }

      Future<BuildOutput> build(BuildInput input) async {
        final output = BuildOutputBuilder();
        await library().build(input, output);
        return BuildOutput(output.json);
      }

      List<String> loggedArguments() =>
          File.fromUri(log.resolve('arguments')).readAsLinesSync();

      Map<String, String> loggedEnvironment() => {
        for (final line in File.fromUri(
          log.resolve('environment'),
        ).readAsLinesSync())
          if (line.indexOf('=') case final separator when separator > 0)
            line.substring(0, separator): line.substring(separator + 1),
      };

      test('names the crate missing from the workspace', () async {
        final output = BuildOutputBuilder();

        await expectLater(
          library(packages: [])
              .build(input(OS.linux, Architecture.arm64), output),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('native/hub/Cargo.toml'),
            ),
          ),
        );
      });

      test('names the crate without a library target', () async {
        final output = BuildOutputBuilder();
        final packages = [
          {
            'name': 'hub',
            'manifest_path': workspace
                .resolve('native/hub/Cargo.toml')
                .toFilePath(),
            'targets': [
              {
                'kind': ['bin'],
                'name': 'hub',
              },
            ],
          },
        ];

        await expectLater(
          library(packages: packages)
              .build(input(OS.linux, Architecture.arm64), output),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              contains('hub has no library target'),
            ),
          ),
        );
      });

      test('bundles the cdylib cargo builds for the host', () async {
        final output = await build(input(OS.linux, Architecture.arm64));

        expect(output.assets.code.single.id, 'package:app/hub');
        expect(
          output.assets.code.single.file,
          workspace.resolve('target/debug/libhub.so'),
        );
        expect(loggedArguments(), isNot(contains('--target')));
        expect(loggedArguments(), contains('link-arg=-Wl,-soname,libhub.so'));
      });

      test(
        'returns the library it built, for hooks that bundle more',
        () async {
          final built = await library().build(
            input(OS.windows, Architecture.arm64),
            BuildOutputBuilder(),
          );

          expect(built, workspace.resolve('target/debug/hub.dll'));
        },
      );

      test('adds the hook\'s variables to those of the target', () async {
        await library(
          environment: {
            'PKG_CONFIG_PATH': '/gstreamer/lib/pkgconfig',
            'MACOSX_DEPLOYMENT_TARGET': '14.0',
          },
        ).build(input(OS.macOS, Architecture.arm64), BuildOutputBuilder());

        final environment = loggedEnvironment();
        expect(environment['PKG_CONFIG_PATH'], '/gstreamer/lib/pkgconfig');
        expect(environment['MACOSX_DEPLOYMENT_TARGET'], '14.0');
        expect(environment, contains('PATH'));
      });

      test('passes the deployment target for macOS', () async {
        await build(input(OS.macOS, Architecture.arm64));

        expect(
          loggedArguments(),
          containsAllInOrder(['--target', 'aarch64-apple-darwin']),
        );
        final environment = loggedEnvironment();
        expect(environment['MACOSX_DEPLOYMENT_TARGET'], '13.3');
        expect(environment, isNot(contains('IPHONEOS_DEPLOYMENT_TARGET')));
      });

      test('passes the deployment target for an iOS device', () async {
        await build(
          input(
            OS.iOS,
            Architecture.arm64,
            deploymentVersion: AppleVersion(15, minor: 2, patch: 1),
          ),
        );

        expect(
          loggedArguments(),
          containsAllInOrder(['--target', 'aarch64-apple-ios']),
        );
        final environment = loggedEnvironment();
        expect(environment['IPHONEOS_DEPLOYMENT_TARGET'], '15.2.1');
        expect(environment, isNot(contains('MACOSX_DEPLOYMENT_TARGET')));
      });

      test('passes the deployment target for the iOS simulator', () async {
        await build(
          input(
            OS.iOS,
            Architecture.arm64,
            iOSSdk: IOSSdk.iPhoneSimulator,
            deploymentVersion: AppleVersion(15),
          ),
        );

        expect(
          loggedArguments(),
          containsAllInOrder(['--target', 'aarch64-apple-ios-sim']),
        );
        expect(loggedEnvironment()['IPHONEOS_DEPLOYMENT_TARGET'], '15.0');
      });

      test('builds for the deployment target the app states', () async {
        const defines = {
          'ios_deployment_target': '16.4',
          'macos_deployment_target': '12.0',
        };

        await build(input(OS.macOS, Architecture.arm64, userDefines: defines));
        expect(loggedEnvironment()['MACOSX_DEPLOYMENT_TARGET'], '12.0');
        expect(
          loggedEnvironment(),
          isNot(contains('IPHONEOS_DEPLOYMENT_TARGET')),
        );

        await build(input(OS.iOS, Architecture.arm64, userDefines: defines));
        expect(loggedEnvironment()['IPHONEOS_DEPLOYMENT_TARGET'], '16.4');
        expect(
          loggedEnvironment(),
          isNot(contains('MACOSX_DEPLOYMENT_TARGET')),
        );
      });

      test('refuses a deployment target that is not a version', () async {
        for (final target in [12.0, 12, '12', 'macOS 12.0']) {
          await expectLater(
            build(
              input(
                OS.macOS,
                Architecture.arm64,
                userDefines: {'macos_deployment_target': target},
              ),
            ),
            throwsArgumentError,
            reason: '$target',
          );
        }
      });

      test(
        'points Android builds at the NDK clang for the API level',
        () async {
          final bin = temp.uri.resolve('ndk/bin/');
          for (final tool in ['clang', 'aarch64-linux-android24-clang']) {
            File.fromUri(bin.resolve(tool)).createSync(recursive: true);
          }
          await build(
            input(
              OS.android,
              Architecture.arm64,
              cCompiler: CCompilerConfig(
                compiler: bin.resolve('clang'),
                linker: bin.resolve('ld.lld'),
                archiver: bin.resolve('llvm-ar'),
              ),
            ),
          );

          final environment = loggedEnvironment();
          final clang = bin
              .resolve('aarch64-linux-android24-clang')
              .toFilePath();
          expect(environment['CC_aarch64_linux_android'], clang);
          expect(
            environment['CXX_aarch64_linux_android'],
            bin.resolve('aarch64-linux-android24-clang++').toFilePath(),
          );
          expect(
            environment['AR_aarch64_linux_android'],
            bin.resolve('llvm-ar').toFilePath(),
          );
          expect(
            environment['CARGO_TARGET_AARCH64_LINUX_ANDROID_LINKER'],
            clang,
          );
        },
      );

      test('depends on the manifests and workspace sources', () async {
        final output = await build(input(OS.linux, Architecture.arm64));

        expect(
          output.dependencies,
          containsAll([
            workspace.resolve('Cargo.lock'),
            workspace.resolve('Cargo.toml'),
            workspace.resolve('native/hub/Cargo.toml'),
            workspace.resolve('native/hub/src/lib.rs'),
          ]),
        );
      });

      test('depends on cargo configuration created after the build', () async {
        final output = await build(input(OS.linux, Architecture.arm64));
        final configuration = workspace.resolve('native/.cargo/config.toml');
        final dependency = output.dependencies.singleWhere(
          (dependency) =>
              Link.fromUri(dependency).existsSync() &&
              Link.fromUri(dependency).targetSync() ==
                  configuration.toFilePath(),
        );
        expect(File.fromUri(dependency).existsSync(), isFalse);

        File.fromUri(configuration)
          ..createSync(recursive: true)
          ..writeAsStringSync('[env]\n');

        expect(File.fromUri(dependency).readAsStringSync(), '[env]\n');
      });

      test('names the missing Rust target when cargo fails', () async {
        File.fromUri(log.resolve('fail')).createSync();

        await expectLater(
          build(input(OS.macOS, Architecture.arm64)),
          throwsA(
            isA<ProcessException>().having(
              (exception) => exception.message,
              'message',
              allOf(
                contains('aarch64-apple-darwin'),
                contains('rustup target add aarch64-apple-darwin'),
              ),
            ),
          ),
        );
      });

      test('reports the exit code when the Rust target is installed', () async {
        File.fromUri(log.resolve('fail')).createSync();
        Directory.fromUri(
          sysroot.resolve('lib/rustlib/aarch64-apple-darwin/lib/'),
        ).createSync(recursive: true);

        await expectLater(
          build(input(OS.macOS, Architecture.arm64)),
          throwsA(
            isA<ProcessException>()
                .having((exception) => exception.errorCode, 'errorCode', 101)
                .having(
                  (exception) => exception.message,
                  'message',
                  isNot(contains('rustup')),
                ),
          ),
        );
      });
    },
    skip: Platform.isWindows
        ? 'the stand-in for cargo is a shell script'
        : null,
  );

  group('workspaceSources', () {
    test('keeps workspace sources outside the target directory', () {
      const info =
          '/ws/target/debug/libhub.so: /ws/native/hub/src/lib.rs '
          r'/ws/native/hub/src/with\ space.rs '
          '/home/u/.cargo/registry/src/x/lib.rs '
          '/ws/target/debug/build/out/generated.rs\n'
          '\n'
          '/ws/native/hub/src/lib.rs:\n';
      expect(
        workspaceSources(
          dependencyInfo: info,
          workspaceRoot: Uri.directory('/ws'),
          targetDirectory: Uri.directory('/ws/target'),
        ),
        [
          Uri.file('/ws/native/hub/src/lib.rs'),
          Uri.file('/ws/native/hub/src/with space.rs'),
        ],
      );
    });

    test('is empty without a rule', () {
      expect(
        workspaceSources(
          dependencyInfo: '',
          workspaceRoot: Uri.directory('/ws'),
          targetDirectory: Uri.directory('/ws/target'),
        ),
        isEmpty,
      );
    });
  });
}
