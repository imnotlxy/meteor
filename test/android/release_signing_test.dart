// Guards the release signing of android/app/build.gradle.kts, which no test
// can build on every host: release builds sign with the upload key of Play
// App Signing whose certificate the script knows, and only release APKs,
// never app bundles, may opt into the debug key, and only when no key is
// named.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final buildScript = File('android/app/build.gradle.kts').readAsStringSync();
  String normalized(String code) => code.replaceAll(RegExp(r'\s+'), ' ');

  /// The body of the first block opened by [opening] after [after].
  String block(String opening, {String after = ''}) {
    final start = buildScript.indexOf(opening, buildScript.indexOf(after));
    expect(start, isNonNegative, reason: '$opening not found');
    var depth = 0;
    for (var i = start + opening.length - 1; i < buildScript.length; i++) {
      if (buildScript[i] == '{') depth++;
      if (buildScript[i] == '}' && --depth == 0) {
        return normalized(buildScript.substring(start + opening.length, i));
      }
    }
    fail('$opening is not closed');
  }

  test('the release build type signs with the upload key', () {
    final release = block('release {', after: 'buildTypes {');
    expect(release, contains('signingConfigs.getByName("upload")'));
    const optIn =
        '} else if (debugSignedReleaseApk) { signingConfigs.getByName("debug") }';
    expect(release.replaceFirst(optIn, ''), isNot(contains('debug')));
  });

  test('release builds without the upload key fail', () {
    final script = normalized(buildScript);
    expect(
      script,
      contains(
        'val releaseBuildTask = Regex("pre\\\\w*ReleaseBuild") '
        'val releaseBundleTask = Regex("package\\\\w*ReleaseBundle")',
      ),
    );
    final check = block('gradle.taskGraph.whenReady {');
    expect(
      check,
      contains(
        'if (problem != null && appTasks.any { releaseBuildTask.matches(it) }) '
        '{ if (appTasks.any { releaseBundleTask.matches(it) }) '
        '{ throw GradleException(',
      ),
    );
    expect(check, contains('if (!debugSignedReleaseApk) {'));
    expect(
      block('if (!debugSignedReleaseApk) {', after: 'whenReady'),
      contains('throw GradleException('),
    );
  });

  test('only an explicit opt-in with no key named allows the debug key', () {
    expect(
      normalized(buildScript),
      contains(
        'val debugSignedReleaseApk = uploadPropertiesPath.isNullOrBlank() && '
        'buildSetting("meteorDebugSignedRelease", '
        '"METEOR_DEBUG_SIGNED_RELEASE") == "true" ',
      ),
    );
  });

  test('the upload key must carry the upload certificate', () {
    expect(
      buildScript,
      contains(
        '"CA:BA:E0:6A:53:5E:1A:04:FE:0E:14:1C:90:47:9B:67:CB:D0:69:65:A6:29:'
        'B5:42:4C:54:4D:7B:D4:9B:5F:66"',
      ),
    );
    expect(
      block('fun readUploadKey(path: String?): UploadKey {'),
      contains('checkUploadCertificate(key) return key'),
    );
    expect(
      block('fun checkUploadCertificate(key: UploadKey) {'),
      contains(
        'if (sha256 != uploadCertificateSha256) { throw GradleException(',
      ),
    );
  });
}
