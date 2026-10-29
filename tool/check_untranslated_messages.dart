/// Fails when gen-l10n reported untranslated messages for any shipped locale.
///
/// `app_zh.arb` is intentionally empty: it only exists because gen-l10n needs
/// a base-language file next to `app_zh_Hans.arb`, and the app never resolves
/// to bare `zh`. Its untranslated report is therefore expected and ignored.
library;

import 'dart:convert';
import 'dart:io';

const _placeholderLocales = {'zh'};

void main(List<String> args) {
  final file = File(args.single);
  final report = jsonDecode(file.readAsStringSync()) as Map<String, Object?>;
  final missing = {
    for (final MapEntry(:key, :value) in report.entries)
      if (!_placeholderLocales.contains(key)) key: value as List<Object?>,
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
