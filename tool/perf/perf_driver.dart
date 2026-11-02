// Host side of tool/perf/timeline_perf_test.dart: writes one timeline and
// timeline summary per traced scenario, plus the untraced metrics, to
// $PERF_OUT.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_driver/flutter_driver.dart';
import 'package:integration_test/integration_test_driver.dart';

Future<void> main() {
  final out = Platform.environment['PERF_OUT'] ?? 'build/perf/out/latest';
  return integrationDriver(
    timeout: const Duration(minutes: 20),
    responseDataCallback: (data) async {
      if (data == null) {
        return;
      }
      await Directory(out).create(recursive: true);
      for (final MapEntry(:key, :value) in data.entries) {
        if (key == 'metrics') {
          await File('$out/metrics.json').writeAsString(jsonEncode(value));
          continue;
        }
        final timeline = Timeline.fromJson(value as Map<String, dynamic>);
        await TimelineSummary.summarize(timeline).writeTimelineToFile(
          key,
          destinationDirectory: out,
          includeSummary: true,
        );
      }
    },
  );
}
