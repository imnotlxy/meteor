// The call media room over livekit_client. Only made under a CallMediaLease,
// like everything else that reaches WebRTC (see call_media_engine.dart).
import 'dart:async';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show PlatformException;
import 'package:livekit_client/livekit_client.dart';
// The engine is the only way to hand a room its peer connections, which
// CallFrameEncryption needs to encrypt senders before they send anything.
// ignore: implementation_imports
import 'package:livekit_client/src/core/engine.dart' show Engine;
import 'package:meteor/models/call_session.dart';

import 'call_frame_encryption.dart';
import 'call_media_room.dart';
import 'matrix_rtc_key_provider.dart';
import 'media_projection_shares.dart';
import 'screen_cast_capture.dart';
import 'screen_cast_portal.dart';
import 'screen_source_watcher.dart';
import 'system_screen_picker.dart';

const _connectOptions = ConnectOptions(autoSubscribe: true);

/// What livekit_client threw when connecting, told apart by whether another
/// token may get through. The SFU answers 404 for a room it does not have,
/// as after a restart, which the JWT service makes again with the next
/// token, and a status of 0 when it gave none, as when it cannot be
/// reached; any other client error is the token's own.
@visibleForTesting
CallSfuException sfuConnectFailure(Exception error) => switch (error) {
  ConnectException(:final statusCode) when _refusesToken(statusCode) =>
    CallSfuRefused(error),
  _ => CallSfuException(error),
};

bool _refusesToken(int status) =>
    status >= 400 &&
    status < 500 &&
    status != 404 &&
    status != 408 &&
    status != 429;

/// Takes a [track] of a screen share out of the call and stops it, along
/// with the transceiver it was sent on.
@visibleForTesting
Future<void> unpublishSharedTrack(
  LocalTrack track, {
  required LocalParticipant? participant,
  required bool Function() callClosed,
}) async {
  final publication = participant?.trackPublications.values
      .where((publication) => identical(publication.track, track))
      .firstOrNull;
  final transceiver = track.transceiver;
  // Taken out of the publications at once, so that a reconnect under way
  // does not publish it again.
  if (publication != null) {
    await participant!.removePublishedTrack(publication.sid);
  }
  await track.stop();
  // livekit_client only takes the track off its sender and adds a new
  // transceiver for the next share, so each share would leave its encoder
  // and the frame cryptor's transformer, threads and all, for the rest of
  // the call. Stopped, they go at once, and the next offer turns the
  // section down. A closed call closed its peer connections along with them.
  if (transceiver != null && !callClosed()) {
    try {
      await transceiver.stop();
    } on PlatformException {
      // A peer connection that closed meanwhile took it along.
    }
  }
}

/// A [CallMediaRoomFactory] for LiveKit rooms.
Future<CallMediaRoom> createLiveKitCallMediaRoom({
  required bool encrypted,
  required List<MediaDevice> devices,
}) async {
  final keys = encrypted ? await createMatrixRtcKeyProvider() : null;
  final encryption = keys == null ? null : CallFrameEncryption(keys);
  String? deviceOf(String kind) =>
      devices.where((device) => device.kind == kind).firstOrNull?.deviceId;
  final options = RoomOptions(
    // Video comes only for tiles on screen, at their size, and is sent
    // only in the layers someone receives.
    adaptiveStream: true,
    dynacast: true,
    // Tells livekit_client to publish tracks as encrypted; the encrypting
    // itself is CallFrameEncryption's.
    e2eeOptions: keys == null ? null : E2EEOptions(keyProvider: keys),
    defaultAudioCaptureOptions: AudioCaptureOptions(
      deviceId: deviceOf('audioinput'),
    ),
    defaultCameraCaptureOptions: CameraCaptureOptions(
      deviceId: deviceOf('videoinput'),
    ),
    defaultAudioOutputOptions: AudioOutputOptions(
      deviceId: deviceOf('audiooutput'),
    ),
  );
  final engine = Engine(
    connectOptions: _connectOptions,
    roomOptions: options,
    e2eeManager: encryption,
    peerConnectionCreate: encryption?.createPeerConnection,
  );
  final room = Room(roomOptions: options, engine: engine);
  await encryption?.setup(room);
  return LiveKitCallMediaRoom._(room, engine, keys, encryption);
}

class LiveKitCallMediaRoom implements CallMediaRoom {
  LiveKitCallMediaRoom._(
    this._room,
    this._engine,
    this._keys,
    this._encryption,
  ) {
    _encryption?.onDecryptionChanged = () {
      if (!_disposed) _events.add(const CallMediaRoomChanged());
    };
    _listener = _room.createListener()
      ..on<RoomResumingEvent>(
        (_) => _events.add(const CallMediaRoomReconnecting()),
      )
      // livekit_client tells of a full reconnect, not of resuming, as
      // reconnecting.
      ..on<RoomReconnectingEvent>((_) {
        _rejoining = true;
        _events.add(const CallMediaRoomReconnecting());
      })
      ..on<RoomReconnectedEvent>((_) {
        _rejoining = false;
        _events.add(const CallMediaRoomReconnected());
      })
      ..on<RoomAttemptReconnectEvent>((_) {
        if (_rejoining) _rejoinFailed();
      })
      ..on<RoomDisconnectedEvent>(_onDisconnected)
      ..on<RoomEvent>((event) {
        if (_changes(event)) _events.add(const CallMediaRoomChanged());
      });
  }

  final Room _room;
  final Engine _engine;
  final BaseKeyProvider? _keys;
  final CallFrameEncryption? _encryption;
  late final EventsListener<RoomEvent> _listener;
  final _events = StreamController<CallMediaRoomEvent>.broadcast(sync: true);
  bool _disposed = false;

  /// livekit_client is joining the room anew, with the token it was first
  /// given.
  bool _rejoining = false;

  /// livekit_client gave up and cleaned up after a connection that did not
  /// get through, so there is nothing to disconnect.
  bool _connectFailed = false;
  Future<void>? _disconnecting;

  /// Where the system has a picker of its own, what the user picks there
  /// is captured by the picker's side, not by WebRTC.
  final _systemPicker = SystemScreenPicker.native;

  late final _screenShare = RoomScreenShare<List<LocalTrack>>(
    portal:
        _systemPicker ??
        MediaProjectionShares.native ??
        NativeScreenCastPortal.native,
    sources: NativeScreenSourceWatcher.native,
    publish: (tracks) async {
      final participant = _room.localParticipant;
      if (_disposed || participant == null) {
        throw StateError('The room is gone.');
      }
      for (final track in tracks) {
        switch (track) {
          case LocalVideoTrack():
            await participant.publishVideoTrack(track);
          case LocalAudioTrack():
            await participant.publishAudioTrack(track);
        }
      }
    },
    unpublish: (tracks) async {
      final participant = _room.localParticipant;
      for (final track in tracks) {
        await unpublishSharedTrack(
          track,
          participant: participant,
          callClosed: () => _disposed,
        );
      }
      if (!_disposed) _events.add(const CallMediaRoomChanged());
    },
    onLost: (end) {
      if (_disposed) return;
      _events.add(
        CallMediaRoomScreenShareLost(denied: end == ScreenCastEnd.denied),
      );
    },
    release: (tracks) async {
      for (final track in tracks) {
        await track.stop();
      }
    },
  );

  /// The room itself, for what the controller does not wrap, such as
  /// rendering.
  Room get room => _room;

  static bool _changes(RoomEvent event) =>
      event is ParticipantConnectedEvent ||
      event is ParticipantDisconnectedEvent ||
      event is TrackPublishedEvent ||
      event is TrackUnpublishedEvent ||
      event is TrackSubscribedEvent ||
      event is TrackUnsubscribedEvent ||
      event is TrackMutedEvent ||
      event is TrackUnmutedEvent ||
      event is LocalTrackPublishedEvent ||
      event is LocalTrackUnpublishedEvent ||
      event is ActiveSpeakersChangedEvent;

  void _onDisconnected(RoomDisconnectedEvent event) {
    if (_disposed) return;
    switch (event.reason) {
      case DisconnectReason.clientInitiated:
        return;
      case DisconnectReason.duplicateIdentity ||
          DisconnectReason.participantRemoved ||
          DisconnectReason.roomDeleted:
        _events.add(const CallMediaRoomEnded(CallMediaRoomEnd.replaced));
      default:
        _events.add(const CallMediaRoomEnded(CallMediaRoomEnd.lost));
    }
  }

  /// livekit_client tries joining anew with the same token again and again,
  /// which can never get through once the SFU forgot the room, as a
  /// restarted one has: only the JWT service makes it, when it hands out a
  /// token, so the controller connects with a new one instead. Disconnecting
  /// right away, before the next try is due, keeps livekit_client from
  /// starting it: a disconnect during a try is undone by it, which then
  /// joins under the same identity as the new connection.
  void _rejoinFailed() {
    _rejoining = false;
    if (_disposed) return;
    unawaited(_disconnect());
    _events.add(const CallMediaRoomEnded(CallMediaRoomEnd.lost));
  }

  Future<void> _disconnect() => _disconnecting ??= _room.disconnect();

  @override
  Stream<CallMediaRoomEvent> get events => _events.stream;

  @override
  Future<void> connect(String url, String jwt) async {
    try {
      await _room.connect(url, jwt, connectOptions: _connectOptions);
    } on Exception catch (error) {
      _connectFailed = true;
      throw sfuConnectFailure(error);
    }
  }

  CallMediaRoomParticipant _snapshot(Participant participant) {
    final audio = participant.getTrackPublicationBySource(
      TrackSource.microphone,
    );
    final camera = participant.getTrackPublicationBySource(TrackSource.camera);
    final video = camera?.track;
    final undecryptable =
        _encryption?.undecryptable(participant.identity) ?? false;
    final screen = participant.getTrackPublicationBySource(
      TrackSource.screenShareVideo,
    );
    final screenTrack = screen?.track;
    return CallMediaRoomParticipant(
      identity: participant.identity,
      audioPublished: audio != null,
      audioMuted: audio?.muted ?? false,
      videoPublished: camera != null,
      videoMuted: camera?.muted ?? false,
      video: video is VideoTrack ? video : null,
      screenSharePublished: screen != null,
      screenShareMuted: screen?.muted ?? false,
      screenShare: screenTrack is VideoTrack ? screenTrack : null,
      // The SFU tells who speaks from what they send, which is not played
      // while it cannot be decrypted.
      speaking: participant.isSpeaking && !undecryptable,
      undecryptable: undecryptable,
    );
  }

  @override
  List<CallMediaRoomParticipant> get remoteParticipants => [
    for (final participant in _room.remoteParticipants.values)
      _snapshot(participant),
  ];

  @override
  CallMediaRoomParticipant? get local {
    final participant = _room.localParticipant;
    return participant == null ? null : _snapshot(participant);
  }

  @override
  Future<void> putKey(CallMediaKey key, {required String localIdentity}) =>
      _encryption?.putKey(key, localIdentity: localIdentity) ?? Future.value();

  @override
  Future<void> setMicrophoneEnabled(bool enabled) =>
      _capture(() => _room.localParticipant!.setMicrophoneEnabled(enabled));

  @override
  Future<void> setCameraEnabled(bool enabled) =>
      _capture(() => _room.localParticipant!.setCameraEnabled(enabled));

  LocalTrackPublication<LocalVideoTrack>? get _camera {
    final publication = _room.localParticipant?.getTrackPublicationBySource(
      TrackSource.camera,
    );
    return publication is LocalTrackPublication<LocalVideoTrack>
        ? publication
        : null;
  }

  @override
  String? get cameraDeviceId {
    final camera = _camera;
    final track = camera?.track;
    if (camera == null || track == null || camera.muted) return null;
    final deviceId = track.mediaStreamTrack.getSettings()['deviceId'];
    return deviceId is String ? deviceId : null;
  }

  /// livekit_client starts capturing from the camera it is given whenever
  /// there is a camera track, also one that is muted and sends nothing. A
  /// camera that is off therefore only notes the device, for the track and
  /// for tracks made later, and captures from it once it is turned on.
  Future<void> _useCamera(MediaDevice device) async {
    final track = _camera?.track;
    final options = track?.currentOptions;
    final roomOptions = _engine.roomOptions;
    final noted = roomOptions.defaultCameraCaptureOptions.deviceId;
    _engine.roomOptions = roomOptions.copyWith(
      defaultCameraCaptureOptions: roomOptions.defaultCameraCaptureOptions
          .copyWith(deviceId: device.deviceId),
    );
    if (track == null || options is! CameraCaptureOptions) return;
    if (track.muted) {
      track.currentOptions = options.copyWith(deviceId: device.deviceId);
      return;
    }
    if (noted == device.deviceId) return;
    // Room.setVideoInputDevice does the same but hides a camera that could
    // not be switched to, which leaves the track stopped and still naming
    // the camera before: restarting stops capture before it starts anew.
    try {
      await track.switchCamera(device.deviceId);
    } on Object catch (error) {
      await _room.localParticipant!.setCameraEnabled(false);
      throw CallCaptureException(error);
    }
    Hardware.instance.selectedVideoInput = device;
  }

  @override
  Future<void> setScreenShareEnabled(
    bool enabled, {
    String? source,
    bool audio = false,
  }) async {
    if (!enabled) return _screenShare.stop();
    await _capture(
      () => _screenShare.start((source) async {
        final systemPicker = _systemPicker;
        if (systemPicker != null) {
          return [await _captureSystemPick(systemPicker, source)];
        }
        final options = ScreenShareCaptureOptions(
          sourceId: source,
          captureScreenAudio: audio,
        );
        return audio
            ? await LocalVideoTrack.createScreenShareTracksWithAudio(options)
            : [await LocalVideoTrack.createScreenShareTrack(options)];
      }, source: source),
    );
  }

  /// The track of what the user picked at the system's picker, sent like
  /// any other shared screen, at the size it is captured at.
  static Future<LocalTrack> _captureSystemPick(
    SystemScreenPicker picker,
    String source,
  ) async {
    final captured = await picker.capture(source);
    // livekit_client makes a track only of what it captures itself.
    // ignore: invalid_use_of_internal_member
    return LocalVideoTrack(
      TrackSource.screenShareVideo,
      captured.stream,
      captured.stream.getVideoTracks().first,
      ScreenShareCaptureOptions(
        params: VideoParameters(
          dimensions: VideoDimensions(captured.width, captured.height),
          encoding: VideoParametersPresets.screenShareH1080FPS15.encoding,
        ),
      ),
    );
  }

  Future<void> _capture(Future<void> Function() change) async {
    // flutter_webrtc's getUserMedia throws a String when capture fails.
    try {
      await change();
    } on Object catch (error) {
      throw CallCaptureException(error);
    }
    // A screen share is not waited for when the room goes, and has
    // released what it captured by now.
    if (_disposed) return;
    _events.add(const CallMediaRoomChanged());
  }

  @override
  Future<void> useDevice(MediaDevice device) async {
    try {
      switch (device.kind) {
        case 'audioinput':
          await _room.setAudioInputDevice(device);
        case 'videoinput':
          await _useCamera(device);
        case 'audiooutput':
          await _room.setAudioOutputDevice(device);
      }
    } finally {
      if (!_disposed) _events.add(const CallMediaRoomChanged());
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    // Tracks still waiting for the own key give up, so that disconnecting
    // need not wait for them; the cryptors of the others go only once the
    // peer connections are closed, so nothing is sent unencrypted meanwhile.
    _encryption?.abandon();
    await _listener.dispose();
    await _screenShare.close();
    try {
      if (!_connectFailed) await _disconnect();
      await _room.dispose();
    } finally {
      await _encryption?.close();
      // livekit_client never disposes the key provider.
      await _keys?.keyProvider.dispose();
      await _events.close();
    }
  }
}
