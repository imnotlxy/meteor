// What sharing the screen in a call can do on this platform, and the screens
// and windows there are to share where the app has to ask which one.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;

import 'screen_cast_portal.dart';

/// Who asks the user what to share.
enum ScreenSharePicker {
  /// Screen sharing does not work here yet.
  unsupported,

  /// The system does, as the ScreenCast portal does on Wayland, Android
  /// does before it lets the screen be captured and the system's picker on
  /// macOS: the app asks nothing itself, which would only ask twice.
  system,

  /// Nothing does unless the app asks, as on X11 and Windows.
  app,
}

/// What sharing the screen can do here.
@immutable
class ScreenSharePlatform {
  const ScreenSharePlatform({required this.picker, this.systemAudio = false});

  final ScreenSharePicker picker;

  /// Whether a share also sends what the system plays. On Windows
  /// flutter_webrtc takes what every other app plays for a screen, and what
  /// the window's app plays for a window, so the call's own sound is never
  /// sent back. Not on Linux, where WebRTC could only take everything the
  /// default output plays, the call's own sound with it, which would play
  /// the others their own voices back, not on Android, where WebRTC
  /// captures the screen's picture only, and not on macOS, where
  /// flutter_webrtc takes no sound from outside for a track.
  final bool systemAudio;

  bool get supported => picker != ScreenSharePicker.unsupported;

  /// The platform the app runs on.
  static final current = detect(
    linux: Platform.isLinux,
    android: Platform.isAndroid,
    macos: Platform.isMacOS,
    windows: Platform.isWindows,
    environment: Platform.environment,
    portal: NativeScreenCastPortal.native != null,
  );

  /// [portal] is whether the app can open shares at the ScreenCast portal,
  /// which takes the libwebrtc the Linux app is built with (tool/libwebrtc).
  @visibleForTesting
  static ScreenSharePlatform detect({
    required bool linux,
    required Map<String, String> environment,
    required bool portal,
    bool android = false,
    bool macos = false,
    bool windows = false,
  }) {
    if (linux) return _linux(environment, portal: portal);
    if (windows) {
      return const ScreenSharePlatform(
        picker: ScreenSharePicker.app,
        systemAudio: true,
      );
    }
    return ScreenSharePlatform(
      picker: android || macos
          ? ScreenSharePicker.system
          : ScreenSharePicker.unsupported,
    );
  }

  /// Takes the session for Wayland the way WebRTC does, also for an app
  /// that draws through XWayland. There screens are only shared through
  /// shares the app opens at the portal: left to itself, flutter_webrtc
  /// opens a portal session to list the screens and keeps it, and the
  /// screen with it, until the app exits.
  static ScreenSharePlatform _linux(
    Map<String, String> environment, {
    required bool portal,
  }) {
    final wayland =
        (environment['XDG_SESSION_TYPE'] ?? '').startsWith('wayland') &&
        environment.containsKey('WAYLAND_DISPLAY');
    if (!wayland) {
      return const ScreenSharePlatform(picker: ScreenSharePicker.app);
    }
    return ScreenSharePlatform(
      picker: portal ? ScreenSharePicker.system : ScreenSharePicker.unsupported,
    );
  }
}

enum ScreenShareSourceKind { screen, window }

/// A screen or window there is to share.
@immutable
class ScreenShareSource {
  const ScreenShareSource({
    required this.id,
    required this.name,
    required this.kind,
    required this.thumbnails,
  });

  final String id;
  final String name;
  final ScreenShareSourceKind kind;

  /// Small pictures of it as it is now, JPEG, newest last, for as long as
  /// they are listened to.
  final Stream<Uint8List> Function() thumbnails;
}

/// The screens and windows there are to share, for [ScreenSharePicker.app].
/// Reaches WebRTC, so only to be listed under a `CallMediaLease`.
abstract interface class ScreenShareSourceCatalog {
  Future<List<ScreenShareSource>> list();
}

class WebRtcScreenShareSources implements ScreenShareSourceCatalog {
  const WebRtcScreenShareSources();

  static final _thumbnailSize = webrtc.ThumbnailSize(320, 180);

  // Often enough to show a source soon once it can be captured, and seldom
  // enough not to keep a core capturing one that cannot.
  static Future<void> _pauseBeforeAskingAgain() =>
      Future.delayed(const Duration(seconds: 1));

  @override
  Future<List<ScreenShareSource>> list() async {
    final sources = await webrtc.desktopCapturer.getSources(
      types: [webrtc.SourceType.Screen, webrtc.SourceType.Window],
      thumbnailSize: _thumbnailSize,
    );
    return [
      for (final source in sources)
        ScreenShareSource(
          id: source.id,
          name: source.name,
          kind: source.type == webrtc.SourceType.Window
              ? ScreenShareSourceKind.window
              : ScreenShareSourceKind.screen,
          thumbnails: () => _thumbnailsOf(source),
        ),
    ];
  }

  static Stream<Uint8List> _thumbnailsOf(webrtc.DesktopCapturerSource source) =>
      thumbnailsOf(
        current: source.thumbnail,
        changes: source.onThumbnailChanged.stream,
        ask: () => takeThumbnail(source.id),
      );

  /// Takes a picture of the source [id] names. flutter_webrtc's own
  /// `getThumbnail` fails on every picture it gets (it negates the answer
  /// before testing its type), so the plugin is asked here. A source the
  /// plugin no longer knows fails with a [PlatformException]; an empty
  /// answer is a capture that found nothing.
  @visibleForTesting
  static Future<Uint8List?> takeThumbnail(String id) =>
      webrtc.WebRTC.invokeMethod<Uint8List, dynamic>(
        'getDesktopSourceThumbnail',
        <String, Object?>{
          'sourceId': id,
          'thumbnailSize': {
            'width': _thumbnailSize.width,
            'height': _thumbnailSize.height,
          },
        },
      );

  /// Listing the sources already starts taking their pictures, and each
  /// arrives as a [changes] of its source; [ask] takes another, as one may
  /// have arrived before the source was known or found nothing. Its answer is
  /// what that capture found, so while there is still no picture to show it
  /// asks again after [pause], one answer at a time: a screen that the first
  /// captures cannot take, as on a machine without a GPU, shows up once it
  /// can. A call to the capturer cannot be called off, so cancelling stops
  /// listening and asking, and drops the answer whenever it comes.
  @visibleForTesting
  static Stream<Uint8List> thumbnailsOf({
    required Uint8List? current,
    required Stream<Uint8List> changes,
    Future<Uint8List?> Function()? ask,
    Future<void> Function() pause = _pauseBeforeAskingAgain,
  }) {
    late final StreamController<Uint8List> pictures;
    StreamSubscription<Uint8List>? listening;
    var shown = false;
    var cancelled = false;
    void take(Uint8List? picture) {
      if (picture == null || picture.isEmpty) {
        return;
      }
      shown = true;
      pictures.add(picture);
    }

    Future<void> askUntilShown(Future<Uint8List?> Function() ask) async {
      while (!cancelled) {
        try {
          take(await ask());
        } on Object {
          // A window that closed meanwhile has nothing to show.
          return;
        }
        if (cancelled || shown) {
          return;
        }
        await pause();
      }
    }

    pictures = StreamController(
      onListen: () {
        listening = changes.listen(take);
        take(current);
        if (ask != null) {
          unawaited(askUntilShown(ask));
        }
      },
      onCancel: () {
        cancelled = true;
        return listening?.cancel();
      },
    );
    return pictures.stream;
  }
}
