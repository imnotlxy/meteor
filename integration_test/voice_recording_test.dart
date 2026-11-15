import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart' show Text;
import 'package:material_ui/material_ui.dart' show Icons;

import 'support/e2e_environment.dart';
import 'support/fake_microphone.dart';
import 'support/scenario.dart';

/// Stopping the Linux recorder drops the sound still on its way through the
/// capture pipe, at each of the two segments. The join itself loses nothing,
/// which the merge unit tests hold to the frame.
const _stopLoss = 2 * 0.5;

/// ffprobe counts the Opus pre-skip of 6.5 ms as playing time.
const _opusPreSkip = 0.0065;

/// The recording clock, which shows minutes and seconds of the whole
/// recording, paused segments included.
final _clock = find.textContaining(RegExp(r'^\d:\d\d$'));

int _clockSeconds() {
  final [minutes, seconds] = (_clock.evaluate().single.widget as Text).data!
      .split(':')
      .map(int.parse)
      .toList();
  return minutes * 60 + seconds;
}

String _clockText(int seconds) =>
    '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

Future<double> _playedSeconds(String path) async {
  final probe = await Process.run('ffprobe', [
    '-v',
    'error',
    '-show_entries',
    'format=duration',
    '-of',
    'json',
    path,
  ]);
  expect(probe.exitCode, 0, reason: '${probe.stderr}');
  final format = (jsonDecode(probe.stdout as String) as Map)['format'] as Map;
  return double.parse(format['duration'] as String);
}

Future<void> _expectDecodesCleanly(String path) async {
  final decode = await Process.run('ffmpeg', [
    '-v',
    'warning',
    '-xerror',
    '-i',
    path,
    '-f',
    'null',
    '-',
  ]);
  expect(decode.exitCode, 0, reason: '${decode.stderr}');
}

void main() {
  scenario('a paused and continued recording arrives as one voice message', (
    scenario,
  ) async {
    // Only the Linux recorder takes a microphone of the scenario's. Elsewhere
    // the app records from the machine's own, so how much sound it got is
    // known only from the clock, and the file only from what the app says.
    final microphone = await installFakeMicrophone();
    final me = await scenario.homeserver.register('me');
    final friend = await scenario.homeserver.register('friend');
    final room = await friend.createRoom('Field notes', invite: [me]);
    await me.join(room);

    final app = await scenario.launchApp(signedInAs: me);
    await app.tap(find.text('Field notes'));

    await app.click(find.bySemanticsLabel('Voice message'));
    await app.waitFor(find.byTooltip('Pause recording'));
    await app.waitFor(find.text('0:02'));
    if (microphone != null) {
      await app.waitUntil(
        'two seconds of sound',
        () => microphone.capturedSeconds >= 2,
      );
    }
    await app.shot('locked');

    await app.tap(find.byTooltip('Pause recording'));
    await app.waitFor(find.byTooltip('Continue recording'));
    await app.waitUntil(
      'the recording panel to fade out',
      () => !find.text('0:02').tryEvaluate(),
    );
    await app.shot('paused');

    // Counted from here: the first segment ran on through the screenshot, and
    // a second one that only fills up what is left of four seconds can be too
    // short to count, which leaves nothing to join.
    final capturedBeforeContinuing = microphone?.capturedSeconds;
    await app.tap(find.byTooltip('Continue recording'));
    await app.waitFor(find.byTooltip('Pause recording'));
    await app.waitFor(_clock);
    final firstSegment = _clockSeconds();
    if (microphone != null) {
      await app.waitUntil(
        'two more seconds of sound',
        () => microphone.capturedSeconds >= capturedBeforeContinuing! + 2,
      );
    } else {
      await app.waitFor(find.text(_clockText(firstSegment + 2)));
    }

    await app.tap(find.byTooltip('Send message'));
    final event = await friend.waitForEvent(room, (event) {
      final content = event['content'] as Map?;
      return content?['msgtype'] == 'm.audio';
    });

    final content = event['content']! as Map;
    final info = content['info'] as Map;
    // Media Foundation has no Opus encoder, so Windows records AAC in MP4,
    // as the app does on Apple's systems.
    final (
      mimeType,
      extension,
    ) = Platform.isWindows || Platform.isIOS || Platform.isMacOS
        ? ('audio/mp4', 'm4a')
        : ('audio/ogg', 'ogg');
    expect(info['mimetype'], mimeType);
    expect(content['body'], matches(RegExp('^voice-\\d+\\.$extension\$')));
    final announced = (info['duration'] as int) / 1000;

    final file = File('${E2eEnvironment.outputDir.path}/received.$extension');
    await file.writeAsBytes(await friend.download(content['url'] as String));
    if (microphone != null) {
      final captured = microphone.capturedSeconds;
      await _expectDecodesCleanly(file.path);
      final played = await _playedSeconds(file.path);
      expect(played, closeTo(captured, _stopLoss));
      expect(announced, closeTo(played, _opusPreSkip + 0.001));
    } else {
      // The first segment alone lasts less than a second longer than the
      // clock showed when it was continued, and the second one two seconds.
      expect(announced, greaterThan(firstSegment + 1));
    }

    final mics = find.byIcon(Icons.mic_none_rounded);
    Future<void> composerSettled() => app.waitUntil(
      'the composer to show only its text field',
      () =>
          mics.evaluate().length == 2 &&
          !find.byTooltip('Continue recording').tryEvaluate() &&
          !find.text('Slide to cancel').tryEvaluate(),
    );
    await composerSettled();
    final finger = await app.press(mics.last);
    await app.waitFor(find.text('Slide to cancel'));
    await app.waitFor(find.text('0:01'));
    await app.slide(finger, const Offset(-30, 0));
    await app.shot('holding');
    await app.slide(finger, const Offset(-60, 0));
    await app.release(finger);
    await composerSettled();
  }, skip: noSoundToRecordHere);
}
