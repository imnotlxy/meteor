/// GStreamer playback, as the `video_player` backend on Linux and Windows
/// and the `just_audio` backend on Linux, plus what else the app needs from
/// GStreamer: why a file could not be played, and on Linux a video's still
/// frame and live camera frames.
library;

import 'package:flutter/foundation.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'src/backend.dart';
import 'src/camera.dart';
import 'src/events.dart';
import 'src/just_audio.dart';
import 'src/video_player.dart';

export 'src/camera.dart';
export 'src/events.dart'
    show
        GstFileNotFound,
        GstMissingPlugins,
        GstOtherFailure,
        GstPlaybackFailure,
        GstUnavailable,
        GstUnsupportedFile,
        GstVideoProbe,
        MissingGstPlugin;

class MeteorGstreamer {
  MeteorGstreamer._();

  /// Called by Flutter's plugin registrant as every isolate starts, hot
  /// restarts included.
  static void registerWith() {
    VideoPlayerPlatform.instance = GstVideoPlayer();
    // Audio on Windows stays with `just_audio_windows`.
    if (defaultTargetPlatform == TargetPlatform.linux) {
      JustAudioPlatform.instance = GstJustAudio();
    }
    GstBackend.instance;
  }

  /// Why the last player that opened [uri] could not play it, if it could
  /// not. Typed from GStreamer's own signals, unlike the message that
  /// `video_player` and `just_audio` keep of an error.
  static GstPlaybackFailure? failureFor(String uri) =>
      GstBackend.instance.failureFor(uri);

  /// Reads the video at [path], writing a JPEG still frame to
  /// [thumbnailPath]. Null when GStreamer cannot read it, or once
  /// [cancelled] completes, which is the only way to stop waiting on a file
  /// that keeps GStreamer from ever answering.
  static Future<GstVideoProbe?> probeVideo(
    String path, {
    required String thumbnailPath,
    Future<void>? cancelled,
  }) => GstBackend.instance.probeVideo(
    Uri.file(path).toString(),
    thumbnailPath,
    cancelled: cancelled,
  );

  /// Whether there is a camera to scan with. Unlike [listCameras], this
  /// never asks the user for access.
  static Future<bool> isCameraPresent() =>
      GstBackend.instance.isCameraPresent();

  /// Looks for the cameras there are. Inside Flatpak this asks the camera
  /// portal for access first, which waits for the user to answer.
  static GstCameraLookup listCameras() => GstBackend.instance.listCameras();
}
