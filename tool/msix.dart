// Builds the Windows release and packages it as a signed MSIX at
// build/windows/meteor-<version>-<architecture>.msix. Run through `just msix`
// on Windows, with the Windows SDK and the Visual C++ build tools installed.
//
// Flutter only builds for the host, so the package has the host's
// architecture. It is signed with the certificate METEOR_MSIX_PFX names,
// unlocked by METEOR_MSIX_PFX_PASSWORD; without those, with a self-signed test
// certificate kept outside the repository. Signing needs the network to reach
// the timestamp server, which METEOR_MSIX_TIMESTAMP_URL can replace.
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

const _templatePath = 'windows/packaging/AppxManifest.xml';
const _assetsPath = 'windows/packaging/Assets';
const _defaultTimestampUrl = 'http://timestamp.digicert.com';
const _testSubject = 'CN=Meteor Test';

Future<void> main() async {
  try {
    await _package();
  } on ToolFailure catch (failure) {
    stderr.writeln(failure);
    exitCode = 1;
  }
}

Future<void> _package() async {
  if (!Platform.isWindows) {
    throw const ToolFailure('MSIX packages can only be built on Windows.');
  }
  final architecture = switch (Abi.current()) {
    Abi.windowsArm64 => 'arm64',
    Abi.windowsX64 => 'x64',
    final abi => throw ToolFailure('No MSIX support for $abi'),
  };

  // The package must not ship flutter_webrtc's libwebrtc.dll, which can end
  // the app when a shared window closes.
  await runTool(
    'flutter',
    ['build', 'windows', '--release'],
    runInShell: true,
    environment: {'METEOR_REQUIRE_PATCHED_LIBWEBRTC': '1'},
  );

  final signing = await _signingCertificate();
  final certificate = await _importCertificate(signing);
  final String package;
  try {
    package = await _buildPackage(architecture, certificate);
  } finally {
    if (certificate.importedHere) {
      await _removeCertificate(certificate);
    }
  }

  stdout.writeln('Packaged ${File(package).absolute.path}');
  final certificatePath = signing.publicCertificatePath;
  if (certificatePath != null) {
    stdout.writeln(
      'Signed for testing. To install it, first run this once as '
      'administrator:\n  Import-Certificate -FilePath "$certificatePath" '
      r'-CertStoreLocation Cert:\LocalMachine\TrustedPeople',
    );
  }
}

Future<String> _buildPackage(
  String architecture,
  _ImportedCertificate certificate,
) async {
  final version = msixVersion(File('pubspec.yaml').readAsStringSync());
  final stage = Directory('build/windows/msix/$architecture');
  if (stage.existsSync()) {
    stage.deleteSync(recursive: true);
  }
  _copyDirectory(
    Directory('build/windows/$architecture/runner/Release'),
    stage,
  );
  _copyCppRuntime(architecture, stage);
  _copyDirectory(Directory(_assetsPath), Directory('${stage.path}/Assets'));
  final manifest = File('${stage.path}/AppxManifest.xml')
    ..writeAsStringSync(
      renderManifest(
        File(_templatePath).readAsStringSync(),
        version: version,
        publisher: certificate.subject,
        architecture: architecture,
      ),
    );

  final sdk = _windowsSdkTools();
  await _indexResources('$sdk/makepri.exe', manifest, stage);
  final package = 'build/windows/meteor-$version-$architecture.msix';
  await runTool('$sdk/makeappx.exe', [
    'pack',
    '/o',
    '/h',
    'SHA256',
    '/d',
    stage.path,
    '/p',
    package,
  ]);
  try {
    await runTool(
      '$sdk/signtool.exe',
      signingArguments(
        thumbprint: certificate.thumbprint,
        timestampUrl:
            Platform.environment['METEOR_MSIX_TIMESTAMP_URL'] ??
            _defaultTimestampUrl,
        package: package,
      ),
    );
  } on ToolFailure {
    // signtool signs before it asks for the timestamp, and a package left
    // behind without one would stop installing once the certificate expires.
    File(package).deleteSync();
    rethrow;
  }
  return package;
}

/// The signtool command line. The timestamp keeps the signature valid after
/// the certificate expires.
List<String> signingArguments({
  required String thumbprint,
  required String timestampUrl,
  required String package,
}) => [
  'sign',
  '/fd',
  'SHA256',
  '/s',
  'My',
  '/sha1',
  thumbprint,
  '/tr',
  timestampUrl,
  '/td',
  'SHA256',
  package,
];

/// A step that failed, for the user to read. Holds no tool arguments, unlike
/// [ProcessException], which prints all of them.
class ToolFailure implements Exception {
  const ToolFailure(this.message);

  final String message;

  @override
  String toString() => message;
}

/// The four-part package version of the `version` in [pubspec]: `1.2.3+4`
/// becomes `1.2.3.0`, because the Microsoft Store reserves the last part. The
/// build number stays in the version resource of the executable.
String msixVersion(String pubspec) {
  final match = RegExp(
    r'^version:\s*(\d+)\.(\d+)\.(\d+)(?:\+\d+)?\s*$',
    multiLine: true,
  ).firstMatch(pubspec);
  if (match == null) {
    throw const FormatException(
      'pubspec.yaml needs a version of the form major.minor.patch+build',
    );
  }
  final parts = [for (var i = 1; i <= 3; i++) int.parse(match[i]!)];
  if (parts.any((part) => part > 65535)) {
    throw FormatException('MSIX version parts stop at 65535: $parts');
  }
  return '${parts.join('.')}.0';
}

/// Fills in [template]. The publisher has to equal the subject of the signing
/// certificate, or Windows refuses the package.
String renderManifest(
  String template, {
  required String version,
  required String publisher,
  required String architecture,
}) => template
    .replaceAll('{{version}}', version)
    .replaceAll('{{publisher}}', htmlEscape.convert(publisher))
    .replaceAll('{{architecture}}', architecture);

class _SigningCertificate {
  const _SigningCertificate(
    this.pfxPath,
    this.password, {
    this.publicCertificatePath,
  });

  final String pfxPath;
  final String password;

  /// Set for the test certificate, which machines have to trust by hand.
  final String? publicCertificatePath;
}

Future<_SigningCertificate> _signingCertificate() async {
  final pfxPath = Platform.environment['METEOR_MSIX_PFX'];
  if (pfxPath != null) {
    final password = Platform.environment['METEOR_MSIX_PFX_PASSWORD'];
    if (password == null || password.isEmpty) {
      throw const ToolFailure(
        'METEOR_MSIX_PFX needs METEOR_MSIX_PFX_PASSWORD to be set as well.',
      );
    }
    return _SigningCertificate(pfxPath, password);
  }
  // In the user's directory, so that a machine which trusts it keeps working
  // across clean builds and checkouts.
  final directory = Directory(
    '${Platform.environment['LOCALAPPDATA']}/meteor-msix-test-signing',
  )..createSync(recursive: true);
  final pfx = File('${directory.path}/meteor-test.pfx');
  final publicCertificate = File('${directory.path}/meteor-test.cer');
  final passwordFile = File('${directory.path}/meteor-test.password');
  if (!pfx.existsSync()) {
    final random = Random.secure();
    passwordFile.writeAsStringSync(
      base64Url.encode([for (var i = 0; i < 24; i++) random.nextInt(256)]),
    );
    await _powershell(
      r'''
      $cert = New-SelfSignedCertificate -Type Custom -Subject $env:CERT_SUBJECT `
        -KeyUsage DigitalSignature -FriendlyName 'Meteor MSIX test signing' `
        -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddYears(5) `
        -TextExtension @('2.5.29.37={text}1.3.6.1.5.5.7.3.3', '2.5.29.19={text}')
      $password = ConvertTo-SecureString $env:CERT_PASSWORD -AsPlainText -Force
      Export-PfxCertificate -Cert $cert -FilePath $env:CERT_PFX -Password $password | Out-Null
      Export-Certificate -Cert $cert -FilePath $env:CERT_PUBLIC | Out-Null
      Remove-Item $cert.PSPath -DeleteKey
      ''',
      environment: {
        'CERT_SUBJECT': _testSubject,
        'CERT_PASSWORD': passwordFile.readAsStringSync(),
        'CERT_PFX': pfx.path,
        'CERT_PUBLIC': publicCertificate.path,
      },
    );
  }
  return _SigningCertificate(
    pfx.path,
    passwordFile.readAsStringSync(),
    publicCertificatePath: publicCertificate.absolute.path,
  );
}

class _ImportedCertificate {
  const _ImportedCertificate(this.thumbprint, this.subject, this.importedHere);

  final String thumbprint;
  final String subject;

  /// False if the user's store already held it, which then stays there.
  final bool importedHere;
}

/// Puts the certificate into the user's store for the time of the build, so
/// that signtool finds it by thumbprint: its `/p` option would show the
/// password to every process that can read command lines.
Future<_ImportedCertificate> _importCertificate(
  _SigningCertificate signing,
) async {
  final output = await _powershell(
    r"""
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $password = ConvertTo-SecureString $env:CERT_PASSWORD -AsPlainText -Force
    $pfx = New-Object Security.Cryptography.X509Certificates.X509Certificate2(
      $env:CERT_PFX, $password)
    $present = Test-Path "Cert:\CurrentUser\My\$($pfx.Thumbprint)"
    if (-not $present) {
      Import-PfxCertificate -FilePath $env:CERT_PFX -Password $password `
        -CertStoreLocation Cert:\CurrentUser\My | Out-Null
    }
    $pfx.Thumbprint
    $present
    $pfx.Subject
    """,
    environment: {
      'CERT_PFX': signing.pfxPath,
      'CERT_PASSWORD': signing.password,
    },
  );
  final [thumbprint, present, subject] = const LineSplitter()
      .convert(output.trim())
      .map((line) => line.trim())
      .toList();
  return _ImportedCertificate(thumbprint, subject, present == 'False');
}

Future<void> _removeCertificate(_ImportedCertificate certificate) async {
  await _powershell(
    r'Remove-Item "Cert:\CurrentUser\My\$env:CERT_THUMBPRINT" -DeleteKey',
    environment: {'CERT_THUMBPRINT': certificate.thumbprint},
  );
}

/// Windows has no Visual C++ runtime out of the box, and a sideloaded package
/// cannot pull in the framework package, so the runtime ships in the package.
/// It comes from the Visual Studio that built the app, which need not be the
/// newest one installed.
void _copyCppRuntime(String architecture, Directory stage) {
  final cache = File('build/windows/$architecture/CMakeCache.txt');
  if (!cache.existsSync()) {
    throw ToolFailure('The build left no ${cache.path}.');
  }
  final runtime = cppRuntimeDirectory(
    visualStudioOfBuild(cache.readAsStringSync()),
    architecture,
  );
  for (final library in runtime.listSync().whereType<File>()) {
    library.copySync('${stage.path}/${_baseName(library.path)}');
  }
}

/// The Visual Studio instance CMake recorded in the text of its [cache].
String visualStudioOfBuild(String cache) {
  final match = RegExp(
    r'^CMAKE_GENERATOR_INSTANCE:INTERNAL=(.+)$',
    multiLine: true,
  ).firstMatch(cache);
  final instance = match?[1]?.trim();
  if (instance == null || instance.isEmpty) {
    throw const ToolFailure(
      'CMakeCache.txt names no Visual Studio instance; '
      'is the build using another generator?',
    );
  }
  return instance;
}

/// The directory of the redistributable C++ runtime for [architecture] in the
/// [visualStudio] installation.
Directory cppRuntimeDirectory(String visualStudio, String architecture) {
  final versionFile = File(
    '$visualStudio/VC/Auxiliary/Build/Microsoft.VCRedistVersion.default.txt',
  );
  if (!versionFile.existsSync()) {
    throw ToolFailure('$visualStudio has no C++ redistributable files.');
  }
  final redist = Directory(
    '$visualStudio/VC/Redist/MSVC/'
    '${versionFile.readAsStringSync().trim()}/$architecture',
  );
  final runtimes = redist.existsSync()
      ? redist.listSync().whereType<Directory>().where(
          (directory) =>
              RegExp(r'Microsoft\.VC\d+\.CRT$').hasMatch(directory.path),
        )
      : const <Directory>[];
  if (runtimes.length != 1) {
    throw ToolFailure(
      '${redist.path} has no C++ runtime for $architecture; install the '
      'C++ build tools for that architecture in Visual Studio.',
    );
  }
  return runtimes.single;
}

/// The newest installed SDK's tools for the host.
String _windowsSdkTools() {
  final bin = Directory(
    '${Platform.environment['ProgramFiles(x86)']}/Windows Kits/10/bin',
  );
  final versions = bin.existsSync()
      ? bin
            .listSync()
            .whereType<Directory>()
            .where((directory) => _baseName(directory.path).startsWith('10.'))
            .toList()
      : <Directory>[];
  if (versions.isEmpty) {
    throw ToolFailure('No Windows SDK found in ${bin.path}.');
  }
  versions.sort(
    (a, b) =>
        _versionKey(_baseName(a.path))
            .compareTo(_versionKey(_baseName(b.path))),
  );
  final host = Abi.current() == Abi.windowsArm64 ? 'arm64' : 'x64';
  return '${versions.last.path}/$host';
}

int _versionKey(String version) =>
    version.split('.').fold(0, (key, part) => key * 100000 + int.parse(part));

/// Indexes only the manifest and assets, since Flutter's own files would
/// swamp the resource index.
Future<void> _indexResources(
  String makepri,
  File manifest,
  Directory stage,
) async {
  final project = Directory(
    '${stage.parent.path}/pri-${_baseName(stage.path)}',
  );
  if (project.existsSync()) {
    project.deleteSync(recursive: true);
  }
  project.createSync(recursive: true);
  _copyDirectory(Directory(_assetsPath), Directory('${project.path}/Assets'));
  manifest.copySync('${project.path}/AppxManifest.xml');
  final config = '${project.path}/priconfig.xml';
  await runTool(makepri, [
    'createconfig',
    '/cf',
    config,
    '/dq',
    'en-US',
    '/pv',
    '10.0.0',
    '/o',
  ]);
  await runTool(makepri, [
    'new',
    '/pr',
    project.path,
    '/cf',
    config,
    '/mn',
    '${project.path}/AppxManifest.xml',
    '/of',
    '${stage.path}/resources.pri',
    '/o',
  ]);
}

void _copyDirectory(Directory source, Directory target) {
  target.createSync(recursive: true);
  for (final entity in source.listSync()) {
    final destination = '${target.path}/${_baseName(entity.path)}';
    switch (entity) {
      case File():
        entity.copySync(destination);
      case Directory():
        _copyDirectory(entity, Directory(destination));
      default:
        throw FileSystemException('Unexpected entry', entity.path);
    }
  }
}

String _baseName(String path) => path.split(RegExp(r'[/\\]')).last;

Future<String> _powershell(
  String script, {
  required Map<String, String> environment,
}) async {
  final ProcessResult result;
  try {
    result = await Process.run('powershell', [
      '-NoProfile',
      '-NonInteractive',
      '-Command',
      "\$ErrorActionPreference = 'Stop'\n$script",
    ], environment: environment);
  } on ProcessException catch (error) {
    throw _launchFailure('powershell', error);
  }
  if (result.exitCode != 0) {
    throw ToolFailure('powershell failed: ${result.stderr}');
  }
  return result.stdout as String;
}

/// Runs a tool with its output on the console, and throws [ToolFailure]
/// unless it succeeds.
Future<void> runTool(
  String executable,
  List<String> arguments, {
  bool runInShell = false,
  Map<String, String>? environment,
}) async {
  final int exitCode;
  try {
    final process = await Process.start(
      executable,
      arguments,
      runInShell: runInShell,
      environment: environment,
      mode: ProcessStartMode.inheritStdio,
    );
    exitCode = await process.exitCode;
  } on ProcessException catch (error) {
    throw _launchFailure(executable, error);
  }
  if (exitCode != 0) {
    throw ToolFailure(
      '${_baseName(executable)} failed with exit code $exitCode',
    );
  }
}

ToolFailure _launchFailure(String executable, ProcessException error) =>
    ToolFailure(
      '${_baseName(executable)} could not start: ${error.message} '
      '(error ${error.errorCode})',
    );
