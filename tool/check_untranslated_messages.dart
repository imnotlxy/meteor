/// Fails when gen-l10n reported untranslated messages for any locale.
///
/// `app_zh_Hans.arb` holds no messages of its own: gen-l10n takes what a
/// locale with a script lacks from its base language, `app_zh.arb`, and
/// reports only what both lack.
library;

import 'dart:convert';
import 'dart:io';

void main(List<String> args) {
  final file = File(args.single);
  final report = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final missing = {
    for (final MapEntry(:key, :value) in report.entries)
      key: value as List<Object?>,
  };
  if (missing.isEmpty) {
    return;
  }

  for (final MapEntry(:key, :value) in missing.entries) {
    stderr.writeln('$key is missing ${value.length} message(s):');
    for (final message in value) {
      stderr.writeln('  $message');
    }
  }
  exitCode = 1;
}
