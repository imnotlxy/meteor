// The places that carry the app's version but cannot read `pubspec.yaml`
// themselves; everything else takes it from there at build time.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the latest Flatpak release is the version in pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final version = RegExp(
      r'^version:\s*([^+\s]+)',
      multiLine: true,
    ).firstMatch(pubspec)?.group(1);
    final metainfo = File('flatpak/cc.lxy.meteor.metainfo.xml')
        .readAsStringSync();
    final releases = RegExp(
      r'<release version="([^"]+)" date="(\d{4}-\d{2}-\d{2})"',
    ).allMatches(metainfo).map((m) => (version: m[1], date: m[2]!)).toList();

    expect(version, isNotNull);
    expect(releases, isNotEmpty);
    expect(releases.first.version, version);
    final dates = releases.map((release) => release.date).toList();
    expect(dates, [...dates]..sort((a, b) => b.compareTo(a)));
  });
}
