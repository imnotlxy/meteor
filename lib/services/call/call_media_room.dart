// What the call media controller needs of a LiveKit room, so that it can be
// driven by a fake in tests: livekit_client's `Room` cannot be made without
// WebRTC.
import 'package:livekit_client/livekit_client.dart'
    show MediaDevice, VideoTrack;
import 'package:meteor/models/call_session.dart';

/// One participant of the SFU room as it is now.
class CallMediaRoomParticipant {
  final String identity;
  final bool audioPublished;
  final bool audioMuted;
  final bool videoPublished;
  final bool videoMuted;

  /// The camera's track once subscribed to, `null` in fakes.
  final VideoTrack? video;
  final bool screenSharePublished;
  final bool screenShareMuted;

  /// The shared screen's track once subscribed to, `null` in fakes.
  final VideoTrack? screenShare;
  final bool speaking;

  /// One of its tracks failed to decrypt, or its key is missing.
  final bool undecryptable;

  const CallMediaRoomParticipant({
    required this.identity,
    this.audioPublished = false,
    this.audioMuted = false,
    this.videoPublished = false,
    this.videoMuted = false,
    this.video,
    this.screenSharePublished = false,
    this.screenShareMuted = false,
    this.screenShare,
    this.speaking = false,
    this.undecryptable = false,
  });
}

/// Why the SFU room ended without the controller ending it. Mirrors what
/// matters of livekit_client's `DisconnectReason`.
enum CallMediaRoomEnd {
  /// The connection was lost, and resuming it did not work; a new
  /// connection, with a new token, may.
  lost,

  /// Someone took this device's place in the room, or the room is gone:
  /// connecting again would undo what someone else did.
  replaced,
}

sealed class CallMediaRoomEvent {
  const CallMediaRoomEvent();
}

/// Participants, tracks, mutes or speakers changed.
class CallMediaRoomChanged extends CallMediaRoomEvent {
  const CallMediaRoomChanged();
}

/// LiveKit lost the connection and is resuming it by itself.
class CallMediaRoomReconnecting extends CallMediaRoomEvent {
  const CallMediaRoomReconnecting();
}

class CallMediaRoomReconnected extends CallMediaRoomEvent {
  const CallMediaRoomReconnected();
}

/// The system ended the screen share for something that went wrong, as
/// when it does not let the app record any more ([denied]). A share that
/// just ended is a [CallMediaRoomChanged].
class CallMediaRoomScreenShareLost extends CallMediaRoomEvent {
  const CallMediaRoomScreenShareLost({required this.denied});

  final bool denied;
}

class CallMediaRoomEnded extends CallMediaRoomEvent {
  const CallMediaRoomEnded(this.end);

  final CallMediaRoomEnd end;
}

/// Capture that failed without ending the call, such as a camera that is
/// in use or that the user did not allow.
class CallCaptureException implements Exception {
  const CallCaptureException(this.cause);

  final Object cause;

  @override
  String toString() => 'CallCaptureException($cause)';
}

/// The SFU could not be joined. Carries what livekit_client threw.
class CallSfuException implements Exception {
  const CallSfuException(this.cause);

  final Object cause;

  @override
  String toString() => 'CallSfuException($cause)';
}

/// The SFU refused the token itself, as for a signature or grant it does
/// not take, which a new token from the same service would not change.
class CallSfuRefused extends CallSfuException {
  const CallSfuRefused(super.cause);

  @override
  String toString() => 'CallSfuRefused($cause)';
}

/// An SFU room for one connection: made, connected once, then disposed.
abstract interface class CallMediaRoom {
  /// Never emits after [dispose].
  Stream<CallMediaRoomEvent> get events;

  /// Throws [CallSfuException].
  Future<void> connect(String url, String jwt);

  List<CallMediaRoomParticipant> get remoteParticipants;

  /// This device's own media, once connected.
  CallMediaRoomParticipant? get local;

  /// Puts a media key in: a participant's, or this device's own for a key
  /// without identity, under [localIdentity].
  Future<void> putKey(CallMediaKey key, {required String localIdentity});

  /// Throws [CallCaptureException].
  Future<void> setMicrophoneEnabled(bool enabled);

  /// Throws [CallCaptureException].
  Future<void> setCameraEnabled(bool enabled);

  /// The camera being captured from, as [MediaDevice.deviceId] names it;
  /// `null` while none is, or where the platform does not tell.
  String? get cameraDeviceId;

  /// Shares the screen or window [source] names, as listed by the screen
  /// share sources of the platform, or with `null`, the one the system asks
  /// the user for, with what the system plays if [audio]; or stops
  /// sharing.
  ///
  /// Throws [CallCaptureException].
  Future<void> setScreenShareEnabled(
    bool enabled, {
    String? source,
    bool audio = false,
  });

  /// Where capture and playback go, now and for tracks made later. A camera
  /// that is off is not turned on by it. A camera being captured from that
  /// cannot give way to [device] is off afterwards, with [device] noted for
  /// when it is turned on, and a [CallCaptureException] tells so.
  Future<void> useDevice(MediaDevice device);

  /// Ends the connection; the room emits [CallMediaRoomEnded] no more.
  Future<void> dispose();
}

/// Makes a room: with frame encryption under MatrixRTC keys if [encrypted],
/// capturing from [devices] where given.
typedef CallMediaRoomFactory = Future<CallMediaRoom> Function({
  required bool encrypted,
  required List<MediaDevice> devices,
});
