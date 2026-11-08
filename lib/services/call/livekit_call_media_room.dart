// The call media room over livekit_client. Only made under a CallMediaLease,
// like everything else that reaches WebRTC (see call_media_engine.dart).
import 'dart:async';

import 'package:livekit_client/livekit_client.dart';
// The engine is the only way to hand a room its peer connections, which
// CallFrameEncryption needs to encrypt senders before they send anything.
// ignore: implementation_imports
import 'package:livekit_client/src/core/engine.dart' show Engine;
import 'package:meteor/models/call_session.dart';

import 'call_frame_encryption.dart';
import 'call_media_key_feed.dart';
import 'call_media_room.dart';
import 'matrix_rtc_key_provider.dart';

const _connectOptions = ConnectOptions(autoSubscribe: true);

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
  final room = Room(
    roomOptions: options,
    engine: Engine(
      connectOptions: _connectOptions,
      roomOptions: options,
      e2eeManager: encryption,
      peerConnectionCreate: encryption?.createPeerConnection,
    ),
  );
  await encryption?.setup(room);
  return LiveKitCallMediaRoom._(room, keys, encryption);
}

class LiveKitCallMediaRoom implements CallMediaRoom {
  LiveKitCallMediaRoom._(this._room, this._keys, this._encryption) {
    _encryption?.onReceiverState = _onE2eeState;
    _listener = _room.createListener()
      ..on<RoomReconnectingEvent>(
        (_) => _events.add(const CallMediaRoomReconnecting()),
      )
      ..on<RoomReconnectedEvent>(
        (_) => _events.add(const CallMediaRoomReconnected()),
      )
      ..on<RoomDisconnectedEvent>(_onDisconnected)
      ..on<RoomEvent>((event) {
        if (_changes(event)) _events.add(const CallMediaRoomChanged());
      });
  }

  final Room _room;
  final BaseKeyProvider? _keys;
  final CallFrameEncryption? _encryption;
  late final EventsListener<RoomEvent> _listener;
  final _events = StreamController<CallMediaRoomEvent>.broadcast(sync: true);
  final _undecryptable = <String>{};
  bool _disposed = false;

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

  void _onE2eeState(Participant participant, E2EEState state) {
    if (_disposed) return;
    final identity = participant.identity;
    final failed = switch (state) {
      E2EEState.kMissingKey ||
      E2EEState.kDecryptionFailed ||
      E2EEState.kInternalError => true,
      E2EEState.kNew ||
      E2EEState.kOk ||
      E2EEState.kKeyRatcheted ||
      E2EEState.kEncryptionFailed => false,
    };
    final changed = failed
        ? _undecryptable.add(identity)
        : _undecryptable.remove(identity);
    if (changed) _events.add(const CallMediaRoomChanged());
  }

  @override
  Stream<CallMediaRoomEvent> get events => _events.stream;

  @override
  Future<void> connect(String url, String jwt) async {
    try {
      await _room.connect(url, jwt, connectOptions: _connectOptions);
    } on Exception catch (error) {
      throw CallSfuException(error);
    }
  }

  CallMediaRoomParticipant _snapshot(Participant participant) {
    final audio = participant.getTrackPublicationBySource(
      TrackSource.microphone,
    );
    final camera = participant.getTrackPublicationBySource(TrackSource.camera);
    final video = camera?.track;
    return CallMediaRoomParticipant(
      identity: participant.identity,
      audioPublished: audio != null,
      audioMuted: audio?.muted ?? false,
      videoPublished: camera != null,
      videoMuted: camera?.muted ?? false,
      video: video is VideoTrack ? video : null,
      speaking: participant.isSpeaking,
      undecryptable: _undecryptable.contains(participant.identity),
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
  Future<void> putKey(CallMediaKey key, {required String localIdentity}) {
    final keys = _keys;
    final encryption = _encryption;
    if (keys == null || encryption == null) return Future.value();
    return keyProviderSink(
      keys,
      localIdentity: localIdentity,
      setOwnKeyIndex: (index) => encryption.useOwnKey(localIdentity, index),
    )(key);
  }

  @override
  Future<void> setMicrophoneEnabled(bool enabled) =>
      _capture(() => _room.localParticipant!.setMicrophoneEnabled(enabled));

  @override
  Future<void> setCameraEnabled(bool enabled) =>
      _capture(() => _room.localParticipant!.setCameraEnabled(enabled));

  Future<void> _capture(Future<void> Function() change) async {
    // flutter_webrtc's getUserMedia throws a String when capture fails.
    try {
      await change();
    } on Object catch (error) {
      throw CallCaptureException(error);
    }
    _events.add(const CallMediaRoomChanged());
  }

  @override
  Future<void> useDevice(MediaDevice device) async {
    switch (device.kind) {
      case 'audioinput':
        await _room.setAudioInputDevice(device);
      case 'videoinput':
        await _room.setVideoInputDevice(device);
      case 'audiooutput':
        await _room.setAudioOutputDevice(device);
    }
    _events.add(const CallMediaRoomChanged());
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
    try {
      await _room.disconnect();
      await _room.dispose();
    } finally {
      await _encryption?.close();
      // livekit_client never disposes the key provider.
      await _keys?.keyProvider.dispose();
      await _events.close();
    }
  }
}
