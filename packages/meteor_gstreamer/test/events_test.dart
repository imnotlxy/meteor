import 'dart:ui' show Size;

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_gstreamer/src/events.dart';

void main() {
  test('a missing decoder is told apart by its kind, with what is missing', () {
    final event = GstPlayerEvent.fromJson({
      'type': 'failed',
      'id': 3,
      'failure': {
        'kind': 'missingPlugins',
        'plugins': [
          {
            'description': 'VP8 decoder',
            'installerDetail':
                'gstreamer|1.0|meteor|VP8 decoder|decoder-video/x-vp8',
          },
        ],
      },
    });

    final failure = (event! as GstFailed).failure as GstMissingPlugins;
    expect(failure.plugins.single.description, 'VP8 decoder');
    expect(failure.plugins.single.installerDetail, endsWith('video/x-vp8'));
  });

  test('other failures map to their own types', () {
    GstPlaybackFailure parse(String kind) =>
        GstPlaybackFailure.fromJson({'kind': kind});

    expect(parse('unavailable'), isA<GstUnavailable>());
    expect(parse('notFound'), isA<GstFileNotFound>());
    expect(parse('unsupported'), isA<GstUnsupportedFile>());
    expect(parse('something new'), isA<GstOtherFailure>());
  });

  test('an opened video reports its length and size', () {
    final event = GstPlayerEvent.fromJson({
      'type': 'initialized',
      'id': 1,
      'durationMs': 2000,
      'width': 320,
      'height': 180,
    }) as GstInitialized;

    expect(event.duration, const Duration(seconds: 2));
    expect(event.size, const Size(320, 180));
  });

  test('events from a newer library are ignored', () {
    expect(GstPlayerEvent.fromJson({'type': 'buffering', 'id': 1}), isNull);
  });
}
