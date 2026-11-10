import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

/// A `cdylib` built from one crate of the Cargo workspace and bundled with
/// the app as the code asset `package:<hook package>/<assetName>`.
///
/// Cargo builds into the workspace's own target directory, so builds from
/// Flutter, `cargo nextest` and other checkouts sharing the sccache setup in
/// `.cargo/config.toml` stay incremental. Only the target triple, the profile
/// and, for Android, the NDK toolchain come from the hook input.
///
/// Flutter hands hooks a deployment version of its own for iOS and macOS, not
/// the Xcode project's. An app whose project declares another one states it
/// as the user-define `ios_deployment_target` or `macos_deployment_target` of
/// the hook's package, and the library is built for that.
final class CargoLibrary {
  const CargoLibrary({
    required this.crateDirectory,
    required this.assetName,
    this.targetOSes,
    this.features = const [],
    this.environment = const {},
    this.cargo = 'cargo',
    this.rustc = 'rustc',
  });

  /// The crate's directory, relative to the hook's package root.
  final String crateDirectory;

  final String assetName;

  /// The operating systems the crate supports; on others the hook emits no
  /// asset. Every operating system when null.
  final Set<OS>? targetOSes;

  /// Cargo features of the crate to enable.
  final List<String> features;

  /// Variables added to cargo's environment, for build scripts that look
  /// for a library the hook provides.
  final Map<String, String> environment;

  /// The `cargo` and `rustc` executables, looked up on `PATH` by default.
  final String cargo;
  final String rustc;

  /// Builds the library and adds it to [output]. Returns the built file, or
  /// null when the build has no use for it.
  Future<Uri?> build(BuildInput input, BuildOutputBuilder output) async {
    if (!input.config.buildCodeAssets) {
      return null;
    }
    final code = input.config.code;
    if (targetOSes case final oses? when !oses.contains(code.targetOS)) {
      return null;
    }

    final crateRoot = input.packageRoot.resolve(
      crateDirectory.endsWith('/') ? crateDirectory : '$crateDirectory/',
    );
    final manifest = crateRoot.resolve('Cargo.toml');
    final workspace = await _Workspace.of(cargo, manifest);
    final fileName = code.targetOS.dylibFileName(
      workspace.libraryName(manifest),
    );
    final target = rustTarget(code);
    final hostTarget = await _hostTarget(crateRoot);
    // Flutter does not tell hooks the build mode, but only enables linking
    // for profile and release builds.
    final release = input.config.linkingEnabled;
    final arguments = [
      'rustc',
      '--manifest-path',
      manifest.toFilePath(),
      '--lib',
      '--crate-type',
      'cdylib',
      '--message-format=json-render-diagnostics',
      if (release) '--release',
      if (features.isNotEmpty) ...['--features', features.join(',')],
      // Without `--target`, host builds share dependency artifacts with
      // `cargo test` in the same target directory.
      if (target != hostTarget) ...['--target', target],
      '--',
      // Flutter hashes and copies the library several times per build, which
      // for a debug build with the symbols and DWARF of every dependency
      // (900 MB for hub) would be the slowest part of an incremental build.
      if (!release) ...['-C', 'strip=symbols'],
      ...switch (code.targetOS) {
        // Flutter renames the library's install name to its framework path.
        OS.iOS ||
        OS.macOS => ['-C', 'link-arg=-Wl,-headerpad_max_install_names'],
        // A library loaded by a plugin is only found again by its name once
        // its soname says so.
        OS.linux || OS.android => ['-C', 'link-arg=-Wl,-soname,$fileName'],
        _ => <String>[],
      },
    ];

    final process = await Process.start(
      cargo,
      arguments,
      workingDirectory: crateRoot.toFilePath(),
      environment: {..._environment(input, target), ...environment},
    );
    // Flutter reports a hook's stderr as errors, and cargo's progress goes there.
    final stderrDone = process.stderr.forEach(stdout.add);
    final artifacts = <Uri>[];
    await for (final line
        in process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      final message = _decodeMessage(line);
      if (message == null) {
        stdout.writeln(line);
      } else if (message
          case {
            'reason': 'compiler-artifact',
            'target': {'crate_types': final List<Object?> crateTypes},
          }
          when crateTypes.contains('cdylib')) {
        artifacts.addAll(
          (message['filenames'] as List<Object?>).cast<String>().map(Uri.file),
        );
      }
    }
    await stderrDone;
    final exitCode = await process.exitCode;
    if (exitCode != 0) {
      final missingStandardLibrary =
          target != hostTarget && !await _hasStandardLibrary(crateRoot, target);
      throw ProcessException(
        cargo,
        arguments,
        missingStandardLibrary
            ? 'The Rust standard library for $target is not installed. '
                  'Install it with `rustup target add $target`.'
            : 'cargo exited with code $exitCode',
        exitCode,
      );
    }

    final library = artifacts.firstWhere(
      (artifact) => artifact.pathSegments.last == fileName,
      orElse: () => throw StateError('cargo did not build $fileName'),
    );

    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: assetName,
        linkMode: DynamicLoadingBundled(),
        file: library,
      ),
    );
    output.dependencies.addAll([
      workspace.root.resolve('Cargo.lock'),
      workspace.root.resolve('Cargo.toml'),
      manifest,
      ...workspaceSources(
        dependencyInfo: await File(
          library.toFilePath().replaceFirst(RegExp(r'\.[^./\\]+$'), '.d'),
        ).readAsString(),
        workspaceRoot: workspace.root,
        targetDirectory: workspace.targetDirectory,
      ),
      ...await _trackCargoConfiguration(input, crateRoot),
    ]);
    return library;
  }

  /// Links to every configuration file cargo reads when run in [crateRoot],
  /// for the hook's dependencies.
  ///
  /// The hooks runner cannot depend on a file that does not exist yet, but
  /// it hashes a link's target without taking the link's own time stamp
  /// into account, so a dangling link to a configuration file created later
  /// still makes it rerun the hook.
  Future<List<Uri>> _trackCargoConfiguration(
    BuildInput input,
    Uri crateRoot,
  ) async {
    final directory = Directory.fromUri(
      input.outputDirectory.resolve('cargo-config/'),
    );
    if (directory.existsSync()) {
      await directory.delete(recursive: true);
    }
    await directory.create(recursive: true);
    final configurations = cargoConfigurationFiles(
      workingDirectory: crateRoot,
      cargoHome: _cargoHome(),
    );
    try {
      return [
        for (final (index, configuration) in configurations.indexed)
          (await Link.fromUri(directory.uri.resolve('$index'))
                  .create(configuration.toFilePath()))
              .uri,
      ];
    } on FileSystemException {
      // Windows only lets Developer Mode create symbolic links; then only
      // changes to the existing configuration files rerun the hook.
      return [
        for (final configuration in configurations)
          if (File.fromUri(configuration).existsSync()) configuration,
      ];
    }
  }

  static Uri _cargoHome() {
    final environment = Platform.environment;
    if (environment['CARGO_HOME'] case final cargoHome?) {
      return Uri.directory(cargoHome);
    }
    final home = environment[Platform.isWindows ? 'USERPROFILE' : 'HOME'];
    if (home == null) {
      throw StateError('Cannot find the cargo home without a home directory');
    }
    return Uri.directory(home).resolve('.cargo/');
  }

  Map<String, String> _environment(BuildInput input, String target) {
    final code = input.config.code;
    switch (code.targetOS) {
      case OS.android:
        return _androidEnvironment(code, target);
      case OS.iOS:
        return {
          'IPHONEOS_DEPLOYMENT_TARGET': _deploymentTarget(
            input,
            'ios_deployment_target',
            () => code.iOS.deploymentVersion,
          ),
          ..._withoutXcodePath(),
        };
      case OS.macOS:
        return {
          'MACOSX_DEPLOYMENT_TARGET': _deploymentTarget(
            input,
            'macos_deployment_target',
            () => code.macOS.deploymentVersion,
          ),
          ..._withoutXcodePath(),
        };
      default:
        return const {};
    }
  }

  static String _deploymentTarget(
    BuildInput input,
    String define,
    AppleVersion Function() fromFlutter,
  ) {
    switch (input.userDefines[define]) {
      case null:
        final version = fromFlutter();
        return [
          version.major,
          version.minor,
          if (version.patch != 0) version.patch,
        ].join('.');
      case final String version when _appleVersion.hasMatch(version):
        return version;
      case final other:
        throw ArgumentError.value(
          other,
          define,
          'must be a quoted version such as "26.0"',
        );
    }
  }

  static final _appleVersion = RegExp(r'^\d+\.\d+(\.\d+)?$');

  /// Points cargo and the `cc` crate at the NDK clang wrapper for the app's
  /// minimum API level, which also selects the matching sysroot libraries.
  Map<String, String> _androidEnvironment(CodeConfig code, String target) {
    final compiler = code.cCompiler;
    if (compiler == null) {
      throw StateError('Flutter did not provide the NDK toolchain');
    }
    final clangTarget = switch (target) {
      'armv7-linux-androideabi' => 'armv7a-linux-androideabi',
      _ => target,
    };
    final api = code.android.targetNdkApi;
    final script = Platform.isWindows ? '.cmd' : '';
    final bin = compiler.compiler.resolve('.');
    final clang = bin.resolve('$clangTarget$api-clang$script').toFilePath();
    final clangxx = bin.resolve('$clangTarget$api-clang++$script').toFilePath();
    if (!File(clang).existsSync()) {
      throw StateError('$clang not found; the NDK is too old or incomplete');
    }
    final envTarget = target.replaceAll('-', '_');
    return {
      'CC_$envTarget': clang,
      'CXX_$envTarget': clangxx,
      'AR_$envTarget': compiler.archiver.toFilePath(),
      'CARGO_TARGET_${envTarget.toUpperCase()}_LINKER': clang,
    };
  }

  /// Xcode prepends its platform tool directories to `PATH`, whose `cc` and
  /// `ld` would build host build scripts against the target SDK.
  Map<String, String> _withoutXcodePath() {
    final path = Platform.environment['PATH'];
    if (path == null) {
      return const {};
    }
    return {
      'PATH': path
          .split(':')
          .where((entry) => !entry.contains('/Contents/Developer/'))
          .join(':'),
    };
  }

  // rustup picks the toolchain from the working directory.
  Future<String> _rustc(Uri crateRoot, List<String> arguments) async {
    final result = await Process.run(
      rustc,
      arguments,
      workingDirectory: crateRoot.toFilePath(),
    );
    if (result.exitCode != 0) {
      throw ProcessException(rustc, arguments, '${result.stderr}');
    }
    return result.stdout as String;
  }

  Future<String> _hostTarget(Uri crateRoot) async {
    final host = const LineSplitter()
        .convert(await _rustc(crateRoot, ['-vV']))
        .firstWhere(
          (line) => line.startsWith('host: '),
          orElse: () => throw StateError('rustc -vV did not name a host'),
        );
    return host.substring('host: '.length);
  }

  Future<bool> _hasStandardLibrary(Uri crateRoot, String target) async {
    final sysroot = (await _rustc(crateRoot, ['--print', 'sysroot'])).trim();
    return Directory.fromUri(
      Uri.directory(sysroot).resolve('lib/rustlib/$target/lib/'),
    ).exists();
  }

  static Map<String, Object?>? _decodeMessage(String line) {
    if (!line.startsWith('{')) {
      return null;
    }
    try {
      return jsonDecode(line) as Map<String, Object?>;
    } on FormatException {
      return null;
    }
  }
}

/// The Rust target triple Flutter's [code] configuration asks for.
String rustTarget(CodeConfig code) {
  final os = code.targetOS;
  final architecture = code.targetArchitecture;
  final triple = switch (os) {
    OS.android => switch (architecture) {
      Architecture.arm64 => 'aarch64-linux-android',
      Architecture.arm => 'armv7-linux-androideabi',
      Architecture.x64 => 'x86_64-linux-android',
      Architecture.ia32 => 'i686-linux-android',
      Architecture.riscv64 => 'riscv64-linux-android',
      _ => null,
    },
    OS.iOS => switch ((architecture, code.iOS.targetSdk)) {
      (Architecture.arm64, IOSSdk.iPhoneOS) => 'aarch64-apple-ios',
      (Architecture.arm64, IOSSdk.iPhoneSimulator) => 'aarch64-apple-ios-sim',
      (Architecture.x64, IOSSdk.iPhoneSimulator) => 'x86_64-apple-ios',
      _ => null,
    },
    OS.macOS => switch (architecture) {
      Architecture.arm64 => 'aarch64-apple-darwin',
      Architecture.x64 => 'x86_64-apple-darwin',
      _ => null,
    },
    OS.linux => switch (architecture) {
      Architecture.arm64 => 'aarch64-unknown-linux-gnu',
      Architecture.x64 => 'x86_64-unknown-linux-gnu',
      Architecture.riscv64 => 'riscv64gc-unknown-linux-gnu',
      _ => null,
    },
    OS.windows => switch (architecture) {
      Architecture.arm64 => 'aarch64-pc-windows-msvc',
      Architecture.x64 => 'x86_64-pc-windows-msvc',
      _ => null,
    },
    _ => null,
  };
  if (triple == null) {
    throw UnsupportedError('No Rust target for $os on $architecture');
  }
  return triple;
}

/// The files listed in rustc's [dependencyInfo] (a Makefile-style `.d` file)
/// that belong to the workspace.
///
/// Registry sources never change under a fixed `Cargo.lock`, and generated
/// files in the target directory are rewritten by every build, which the
/// hooks runner would report as modified during the build.
List<Uri> workspaceSources({
  required String dependencyInfo,
  required Uri workspaceRoot,
  required Uri targetDirectory,
}) {
  final firstRule = dependencyInfo.split('\n').first;
  final separator = firstRule.indexOf(': ');
  if (separator < 0) {
    return const [];
  }
  final workspace = workspaceRoot.toFilePath();
  final target = targetDirectory.toFilePath();
  return firstRule
      .substring(separator + 2)
      .split(RegExp(r'(?<!\\) '))
      .where((path) => path.isNotEmpty)
      .map((path) => path.replaceAll(r'\ ', ' '))
      .where((path) => path.startsWith(workspace) && !path.startsWith(target))
      .map(Uri.file)
      .toList();
}

/// The configuration files cargo reads when run in [workingDirectory], in
/// [the order](https://doc.rust-lang.org/cargo/reference/config.html#hierarchical-structure)
/// it looks for them, whether they exist or not.
List<Uri> cargoConfigurationFiles({
  required Uri workingDirectory,
  required Uri cargoHome,
}) {
  final directories = [workingDirectory];
  for (
    var parent = workingDirectory.resolve('..');
    parent != directories.last;
    parent = parent.resolve('..')
  ) {
    directories.add(parent);
  }
  return {
    for (final directory in [
      ...directories.map((directory) => directory.resolve('.cargo/')),
      cargoHome,
    ])
      for (final name in ['config', 'config.toml']) directory.resolve(name),
  }.toList();
}

/// What `cargo metadata` tells about the workspace [manifest] belongs to.
final class _Workspace {
  _Workspace._(this._metadata);

  final Map<String, Object?> _metadata;

  static Future<_Workspace> of(String cargo, Uri manifest) async {
    final arguments = [
      'metadata',
      '--manifest-path',
      manifest.toFilePath(),
      '--no-deps',
      '--format-version',
      '1',
    ];
    final result = await Process.run(cargo, arguments);
    if (result.exitCode != 0) {
      throw ProcessException(cargo, arguments, '${result.stderr}');
    }
    return _Workspace._(
      jsonDecode(result.stdout as String) as Map<String, Object?>,
    );
  }

  Uri get root => Uri.directory(_metadata['workspace_root'] as String);

  Uri get targetDirectory =>
      Uri.directory(_metadata['target_directory'] as String);

  /// The name of the library target of the crate at [manifest], with the
  /// dashes Cargo replaces in file names already replaced.
  String libraryName(Uri manifest) {
    final path = File.fromUri(manifest).resolveSymbolicLinksSync();
    final package = (_metadata['packages'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .firstWhere(
          (package) => package['manifest_path'] == path,
          orElse: () =>
              throw StateError('No crate in the Cargo workspace at $path'),
        );
    final library = (package['targets'] as List<Object?>)
        .cast<Map<String, Object?>>()
        .firstWhere(
          (target) => (target['kind'] as List<Object?>).contains('lib'),
          orElse: () => throw StateError(
            'The crate ${package['name'] ?? path} has no library target',
          ),
        );
    return (library['name'] as String).replaceAll('-', '_');
  }
}
