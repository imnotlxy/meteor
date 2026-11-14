import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/sound_licenses.dart';

void main() {
  test('every shipped sound is credited in the app\'s licenses', () async {
    registerSoundLicenses();
    final credited = await LicenseRegistry.licenses
        .expand((license) => license.paragraphs)
        .map((paragraph) => paragraph.text)
        .join('\n');

    final shipped = Directory('assets/sounds')
        .listSync()
        .whereType<File>()
        .map((file) => file.uri.pathSegments.last)
        .where((name) => !name.endsWith('.md'));
    for (final name in shipped) {
      final stem = name.substring(0, name.lastIndexOf('.'));
      expect(credited, contains(stem), reason: name);
    }
    expect(credited, contains('creativecommons.org/licenses/by-sa/4.0'));
  });
}
