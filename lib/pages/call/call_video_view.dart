// Where a call shows a video track. The renderer behind it needs WebRTC,
// so a test puts a stand-in in its place to see when one is made, built
// and released.
import 'package:livekit_client/livekit_client.dart'
    show VideoTrack, VideoTrackRenderer, VideoViewFit;
import 'package:material_ui/material_ui.dart';

typedef CallVideoRendererBuilder = Widget Function(
  VideoTrack track,
  VideoViewFit fit,
);

/// [track], fitted into the space it is given.
class CallVideoView extends StatelessWidget {
  const CallVideoView({super.key, required this.track, required this.fit});

  final VideoTrack track;
  final VideoViewFit fit;

  @override
  Widget build(BuildContext context) {
    final rendering = context
        .dependOnInheritedWidgetOfExactType<CallVideoRendering>();
    return rendering?.renderer(track, fit) ??
        VideoTrackRenderer(track, fit: fit);
  }
}

/// Renders the video of the [CallVideoView]s under it with [renderer]
/// instead of with WebRTC.
class CallVideoRendering extends InheritedWidget {
  const CallVideoRendering({
    super.key,
    required this.renderer,
    required super.child,
  });

  final CallVideoRendererBuilder renderer;

  @override
  bool updateShouldNotify(CallVideoRendering oldWidget) =>
      renderer != oldWidget.renderer;
}
