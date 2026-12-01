import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';

/// Rust words notifications (`native/meteor-matrix/src/notify/wording.rs`)
/// from the same translations the room list words its previews with. The
/// golden file is what Rust makes of each preview in each language; this
/// holds the room list's wording to it, so the two can't drift apart.
void main() {
  final golden = (jsonDecode(
    File('native/meteor-matrix/src/notify/fixtures/wording.json')
        .readAsStringSync(),
  ) as List).cast<JsonMap>();

  AppLocalizations l10nOf(String locale) => lookupAppLocalizations(
    locale == 'zh_Hans'
        ? const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans')
        : const Locale('en'),
  );

  test('covers both languages and every kind of preview', () {
    expect(golden.map((sample) => sample.string('locale')).toSet(), {
      'en',
      'zh_Hans',
    });
    final types = {
      for (final sample in golden) sample.mapOrNull('preview')!.string('type'),
    };
    expect(
      types,
      MessagePreviewType.values
          .where((type) => type != MessagePreviewType.unknown)
          .map((type) => type.name)
          .toSet(),
    );
  });

  test('the room list words every preview as notifications do', () {
    for (final sample in golden) {
      final preview = MessagePreview.fromJson(sample.mapOrNull('preview')!);
      expect(
        preview.describe(l10nOf(sample.string('locale'))),
        sample.string('described'),
        reason: jsonEncode(sample),
      );
    }
  });
}
