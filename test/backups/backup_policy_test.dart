import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:xml/xml.dart';

/// Meteor's data must not reach system backups or another device, since a
/// copy of its tokens and keys is a clone of the device (docs/backups.md).
/// Each platform's rule lives in a file of its own build, so this reads them.
void main() {
  group('Android', () {
    const manifestPath = 'android/app/src/main/AndroidManifest.xml';
    const androidNamespace = 'http://schemas.android.com/apk/res/android';

    XmlElement application() =>
        XmlDocument.parse(File(manifestPath).readAsStringSync()).rootElement
            .getElement('application')!;

    test('backups are off', () {
      expect(
        application().getAttribute(
          'allowBackup',
          namespaceUri: androidNamespace,
        ),
        'false',
      );
    });

    group('the data extraction rules', () {
      XmlElement rules() {
        final reference = application().getAttribute(
          'dataExtractionRules',
          namespaceUri: androidNamespace,
        );
        expect(reference, startsWith('@xml/'));
        final file = File(
          'android/app/src/main/res/xml/'
          '${reference!.substring('@xml/'.length)}.xml',
        );
        return XmlDocument.parse(file.readAsStringSync()).rootElement;
      }

      const domains = {
        'root',
        'file',
        'database',
        'sharedpref',
        'external',
        'device_root',
        'device_file',
        'device_database',
        'device_sharedpref',
      };

      for (final section in ['cloud-backup', 'device-transfer']) {
        test('leave every domain out of $section', () {
          final element = rules().getElement(section);
          expect(element, isNotNull);
          final rulesOfSection = element!.childElements.toList();
          expect(rulesOfSection.map((rule) => rule.name.local).toSet(), {
            'exclude',
          });
          expect({
            for (final rule in rulesOfSection)
              if (rule.getAttribute('path') == '.') rule.getAttribute('domain'),
          }, domains);
        });
      }
    });
  });

  group('iOS and macOS', () {
    for (final (platform, runner) in [
      ('ios', 'ios/Runner/AppDelegate.swift'),
      ('macos', 'macos/Runner/MainFlutterWindow.swift'),
    ]) {
      test('$platform builds the exclusion into the app', () {
        final project = File('$platform/Runner.xcodeproj/project.pbxproj')
            .readAsStringSync();
        final runnerSources = RegExp(
          r'/\* AppDelegate\.swift in Sources \*/,\n(?:\t+[^\n]*\n)*?\t+\);',
        ).firstMatch(project);
        expect(runnerSources, isNotNull);
        expect(
          runnerSources![0],
          contains('/* BackupExclusion.swift in Sources */'),
        );
        expect(project, contains('path = ../darwin/Storage;'));
      });

      test('$platform answers excludeFromBackup with the exclusion', () {
        final source = File(runner).readAsStringSync();
        final handler = RegExp(
          r'case "excludeFromBackup":\n(.*?)\n      case ',
          dotAll: true,
        ).firstMatch(source);
        expect(handler, isNotNull);
        expect(handler![1], contains('BackupExclusion.exclude(directory:'));
      });
    }

    test('the app keeps its data directory out before it starts', () {
      final main = File('lib/main.dart').readAsStringSync();
      expect(main, contains('await AppDataDirectory.prepare();'));
      expect(
        main.indexOf('AppDataDirectory.prepare()'),
        lessThan(main.indexOf('MeteorNative.initialize()')),
      );
    });

    test('prepare excludes the directory it resolved', () async {
      final excluded = <String>[];
      final directory = await AppDataDirectory.prepare(
        resolveDirectory: () async => '/data/meteor',
        excludeFromBackup: (path) async => excluded.add(path),
      );
      expect(directory, '/data/meteor');
      expect(excluded, ['/data/meteor']);
    });

    test('prepare still gives the directory when excluding failed', () async {
      final directory = await AppDataDirectory.prepare(
        resolveDirectory: () async => '/data/meteor',
        excludeFromBackup: (_) async => throw Exception('read-only'),
      );
      expect(directory, '/data/meteor');
    });
  });
}
