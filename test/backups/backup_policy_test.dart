import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xml/xml.dart';

/// Meteor's data must not reach system backups or another device, since a
/// copy of its tokens and keys is a clone of the device (docs/backups.md).
/// Android's rule lives in its manifest, so this reads it.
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
}
