import 'dart:io';

// The capture command is the one seam of the Linux recorder, and it is not
// exported.
// ignore_for_file: implementation_imports
import 'package:record_linux/record_linux.dart';
import 'package:record_linux/src/capture_pipeline.dart';
import 'package:record_linux/src/linux_recorder.dart';
import 'package:record_platform_interface/record_platform_interface.dart';

import 'e2e_environment.dart';

/// A microphone for a session that has no sound server: a tone in real time,
/// in place of parecord. Encoding and the file on disk stay the real
/// recorder's, so what gets sent is what a user's recording would be.
class FakeMicrophone {
  static final _progressLine = RegExp(r'^out_time_us=(\d+)$', multiLine: true);

  final Directory _reports;

  FakeMicrophone._(this._reports);

  /// How much sound the app has been given, over all its recordings so far.
  /// The clock on screen starts before the first sound arrives, by as long
  /// as the capture process takes to come up.
  double get capturedSeconds {
    final microseconds = _reports.listSync().whereType<File>().fold(0, (
      total,
      report,
    ) {
      final last = _progressLine
          .allMatches(report.readAsStringSync())
          .lastOrNull;
      return total + (last == null ? 0 : int.parse(last[1]!));
    });
    return microseconds / Duration.microsecondsPerSecond;
  }
}

/// Why the scenarios that record skip themselves here, if they do. macOS
/// asks the user before an app records, and answers no at once, without
/// asking, for an app started from an ssh session as `tool/e2e/remote.sh`
/// starts it.
final String? noMicrophoneHere = Platform.isMacOS
    ? 'macOS gives no microphone to an app started over ssh'
    : null;

/// Why the scenarios that check what was recorded skip themselves here, if
/// they do. The app on macOS and the iOS simulator record from the audio
/// input of the Mac, if it has one, and otherwise write no sound.
final String? noSoundToRecordHere = E2eEnvironment.audioInput == false
    ? 'the host has no audio input'
    : noMicrophoneHere;

/// Null elsewhere than on Linux, whose recorder is the only one with a seam
/// for another microphone: there the app records from the machine's own.
Future<FakeMicrophone?> installFakeMicrophone() async {
  if (!Platform.isLinux) {
    return null;
  }
  final directory = await Directory.systemTemp.createTemp('microphone');
  final reports = await Directory('${directory.path}/reports').create();
  final capture = File('${directory.path}/parecord');
  await capture.writeAsString(
    '#!/bin/sh\n'
    'exec ffmpeg -v quiet -progress ${reports.path}/\$\$ -stats_period 0.1 '
    '-re -f lavfi -i sine=frequency=440 -f s16le -ar 48000 -ac 1 -\n',
  );
  await Process.run('chmod', ['+x', capture.path]);
  RecordPlatform.instance = RecordLinux(
    newRecorder: () =>
        LinuxRecorder(pipeline: CapturePipeline(parecordBin: capture.path)),
  );
  return FakeMicrophone._(reports);
}
