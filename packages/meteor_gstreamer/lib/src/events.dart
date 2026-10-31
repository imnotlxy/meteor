import 'dart:ui' show Size;

/// A plugin GStreamer looked for and did not find, as `pbutils` names it.
class MissingGstPlugin {
  /// Localized by GStreamer, e.g. "H.264 (Main Profile) decoder".
  final String description;

  /// The codec installer string, which tells what kind of element is
  /// missing, e.g. `decoder-video/x-h264`.
  final String installerDetail;

  const MissingGstPlugin({
    required this.description,
    required this.installerDetail,
  });

  factory MissingGstPlugin.fromJson(Map<String, Object?> json) =>
      MissingGstPlugin(
        description: json['description'] as String? ?? '',
        installerDetail: json['installerDetail'] as String? ?? '',
      );
}

/// Why GStreamer could not play a file.
sealed class GstPlaybackFailure {
  const GstPlaybackFailure();

  factory GstPlaybackFailure.fromJson(Map<String, Object?> json) =>
      switch (json['kind']) {
        'missingPlugins' => GstMissingPlugins([
          for (final plugin in json['plugins'] as List<Object?>? ?? const [])
            MissingGstPlugin.fromJson(plugin as Map<String, Object?>),
        ]),
        'unavailable' => const GstUnavailable(),
        'notFound' => const GstFileNotFound(),
        'unsupported' => const GstUnsupportedFile(),
        _ => const GstOtherFailure(),
      };

  /// The error code playback errors carry, for logs; decisions use the type.
  String get code;
}

/// Installing GStreamer plugins would make the file playable. [plugins] may
/// be empty when GStreamer did not say which.
final class GstMissingPlugins extends GstPlaybackFailure {
  final List<MissingGstPlugin> plugins;

  const GstMissingPlugins(this.plugins);

  @override
  String get code => 'missingPlugins';
}

/// GStreamer could not be loaded or initialized at all.
final class GstUnavailable extends GstPlaybackFailure {
  const GstUnavailable();

  @override
  String get code => 'unavailable';
}

final class GstFileNotFound extends GstPlaybackFailure {
  const GstFileNotFound();

  @override
  String get code => 'notFound';
}

final class GstUnsupportedFile extends GstPlaybackFailure {
  const GstUnsupportedFile();

  @override
  String get code => 'unsupported';
}

final class GstOtherFailure extends GstPlaybackFailure {
  const GstOtherFailure();

  @override
  String get code => 'failed';
}

/// What Rust reports about one player, `rust/src/events.rs`.
sealed class GstPlayerEvent {
  const GstPlayerEvent();

  static GstPlayerEvent? fromJson(Map<String, Object?> json) {
    Duration? millis(String key) => switch (json[key]) {
      final int value => Duration(milliseconds: value),
      _ => null,
    };
    final position = millis('positionMs') ?? Duration.zero;
    return switch (json['type']) {
      'initialized' => GstInitialized(
        duration: millis('durationMs'),
        size: Size(
          (json['width'] as int? ?? 0).toDouble(),
          (json['height'] as int? ?? 0).toDouble(),
        ),
      ),
      'durationChanged' => GstDurationChanged(millis('durationMs')),
      'playing' => GstPlayingChanged(
        playing: json['playing'] as bool? ?? false,
        position: position,
      ),
      'seekDone' => GstSeekDone(position),
      'completed' => GstCompleted(position),
      'failed' => GstFailed(
        GstPlaybackFailure.fromJson(
          json['failure'] as Map<String, Object?>? ?? const {},
        ),
      ),
      _ => null,
    };
  }
}

final class GstInitialized extends GstPlayerEvent {
  final Duration? duration;
  final Size size;

  const GstInitialized({required this.duration, required this.size});
}

final class GstDurationChanged extends GstPlayerEvent {
  final Duration? duration;

  const GstDurationChanged(this.duration);
}

final class GstPlayingChanged extends GstPlayerEvent {
  final bool playing;
  final Duration position;

  const GstPlayingChanged({required this.playing, required this.position});
}

final class GstSeekDone extends GstPlayerEvent {
  final Duration position;

  const GstSeekDone(this.position);
}

final class GstCompleted extends GstPlayerEvent {
  final Duration position;

  const GstCompleted(this.position);
}

final class GstFailed extends GstPlayerEvent {
  final GstPlaybackFailure failure;

  const GstFailed(this.failure);
}

/// A video's size, length and still frame, read before sending it.
class GstVideoProbe {
  final int width;
  final int height;
  final Duration? duration;

  /// Where the still frame was written as JPEG.
  final String thumbnailPath;
  final int thumbnailWidth;
  final int thumbnailHeight;

  const GstVideoProbe({
    required this.width,
    required this.height,
    required this.duration,
    required this.thumbnailPath,
    required this.thumbnailWidth,
    required this.thumbnailHeight,
  });
}
