import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor_gstreamer/meteor_gstreamer.dart';

typedef PlaybackProblemResolver = PlaybackProblem Function(String path);

/// Why a local media file could not be played, as far as the platform's
/// player tells it apart. Only on Linux are missing codecs named, as only
/// there can the user install them: Windows plays with the GStreamer the app
/// carries. Elsewhere every failure is [MediaNotPlayable].
sealed class PlaybackProblem {
  const PlaybackProblem();

  /// Asks the player that last opened [path] why it failed.
  static PlaybackProblem forFile(String path) {
    if (kIsWeb || !Platform.isLinux) {
      return const MediaNotPlayable();
    }
    final uri = Uri.file(File(path).absolute.path).toString();
    return switch (MeteorGstreamer.failureFor(uri)) {
      GstMissingPlugins(:final plugins) => MissingCodecs(
        plugins.map((plugin) => plugin.description).toSet().toList(),
      ),
      GstUnavailable() => const PlayerUnavailable(),
      _ => const MediaNotPlayable(),
    };
  }
}

/// GStreamer lacks the decoders or demuxers the file needs.
class MissingCodecs extends PlaybackProblem {
  /// GStreamer's descriptions of what is missing, e.g. "H.264 decoder".
  final List<String> descriptions;

  const MissingCodecs(this.descriptions);
}

/// GStreamer itself could not be loaded.
class PlayerUnavailable extends PlaybackProblem {
  const PlayerUnavailable();
}

class MediaNotPlayable extends PlaybackProblem {
  const MediaNotPlayable();
}

/// Larger than the media cache, so it can only be played once downloaded.
class MediaTooLarge extends PlaybackProblem {
  const MediaTooLarge();
}

/// The Flatpak gets its codecs from a runtime extension rather than from
/// system packages, so it needs its own install instructions.
final bool runsInFlatpak =
    !kIsWeb && Platform.isLinux && Platform.environment['FLATPAK_ID'] != null;
