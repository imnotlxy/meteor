// The media of one room's call: follows the call session in Rust, joins the
// SFU with the token it yields once this device is in the call, puts in the
// media keys, captures the microphone and camera, and tells who is there
// with what media as Matrix members see it.
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart'
    show MediaDevice, VideoTrack;
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/native/hub.dart';

import 'call_media_devices.dart';
import 'camera_portal.dart';
import 'call_media_engine.dart';
import 'call_media_key_feed.dart';
import 'call_media_room.dart';
import 'call_session_link.dart';
import 'livekit_call_media_room.dart';
import 'screen_cast_portal.dart' show ScreenShareDenied;
import 'screen_share_platform.dart';

enum CallMediaPhase {
  /// This device is not in the call, or not yet.
  idle,
  connecting,
  connected,

  /// The connection was lost and is being made again: by LiveKit, or once
  /// that did not work, anew, until it gets through. Between the attempts,
  /// [CallMediaState.failure] tells why the last one did not, and
  /// [CallMediaController.retry] makes the next one now.
  reconnecting,

  /// See [CallMediaState.failure]; [CallMediaController.retry] tries again.
  failed,
}

enum CallMediaFailure {
  /// Linux without a sound server WebRTC can use.
  noAudioService,

  /// The call session gave no token for the SFU, or no media keys.
  session,

  /// The SFU could not be reached, or the connection to it was lost for
  /// good.
  sfuUnreachable,

  /// Something took this device's place on the SFU, or removed it.
  replaced,

  /// WebRTC refused something else the media needs.
  media,
}

/// One device in the call, as the call's members and the SFU tell of it.
class CallMediaParticipant {
  /// Its membership; `null` for media on the SFU that no membership claims,
  /// which the user should be told of.
  final CallParticipant? member;

  /// Its identity on the SFU, `null` while it has no media there.
  final String? identity;

  /// Its media keys come from a device nobody can vouch for.
  final bool unverifiedDevice;
  final bool audioPublished;
  final bool audioMuted;
  final bool videoPublished;
  final bool videoMuted;

  /// The camera's track, once there is one to show.
  final VideoTrack? video;
  final bool screenSharePublished;
  final bool screenShareMuted;

  /// The shared screen's track, once there is one to show.
  final VideoTrack? screenShare;
  final bool speaking;

  /// Its media does not decrypt, or its key is missing.
  final bool undecryptable;

  const CallMediaParticipant({
    required this.member,
    required this.identity,
    required this.unverifiedDevice,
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

  bool get hasAudio => audioPublished && !audioMuted;
  bool get hasVideo => videoPublished && !videoMuted;
  bool get hasScreenShare => screenSharePublished && !screenShareMuted;
}

/// What this device sends.
class CallMediaLocal {
  /// What the user asked for, kept across connections.
  final bool microphoneWanted;
  final bool cameraWanted;

  /// What the SFU gets.
  final bool microphoneOn;
  final bool cameraOn;
  final VideoTrack? video;

  /// The screen goes to the SFU. Only ever on the user's say, each time:
  /// a share ends with the connection it was made on.
  final bool screenShareOn;

  /// The last attempt to capture failed, such as for a device in use or
  /// access the user did not allow.
  final bool microphoneFailed;
  final bool cameraFailed;
  final bool screenShareFailed;

  /// The last attempt to share the screen failed because the system does
  /// not let the app record it, which the user changes in its settings.
  final bool screenShareDenied;

  const CallMediaLocal({
    this.microphoneWanted = false,
    this.cameraWanted = false,
    this.microphoneOn = false,
    this.cameraOn = false,
    this.video,
    this.screenShareOn = false,
    this.microphoneFailed = false,
    this.cameraFailed = false,
    this.screenShareFailed = false,
    this.screenShareDenied = false,
  });
}

class CallMediaDevices {
  final List<MediaDevice> audioInputs;
  final List<MediaDevice> videoInputs;
  final List<MediaDevice> audioOutputs;

  /// The devices the call uses where it chose them, by kind: the one the
  /// user chose, or while that one is gone, the one that stands in for it.
  /// The other kinds are the system's.
  final Map<CallDeviceKind, MediaDevice> chosen;

  /// The device of each kind that the call uses, chosen or not, as far as
  /// that is known; for a camera that is off, the one it will capture from.
  final Map<CallDeviceKind, MediaDevice> inUse;
  final CallDeviceChoice choice;

  /// WebRTC listed the devices: before, no list tells that there are none.
  final bool listed;

  const CallMediaDevices({
    this.audioInputs = const [],
    this.videoInputs = const [],
    this.audioOutputs = const [],
    this.chosen = const {},
    this.inUse = const {},
    required this.choice,
    this.listed = false,
  });

  /// What there is to choose from of [kind], each device once.
  CallDeviceOptions optionsOf(CallDeviceKind kind) => CallDeviceOptions.of(
    switch (kind) {
      CallDeviceKind.audioInput => audioInputs,
      CallDeviceKind.videoInput => videoInputs,
      CallDeviceKind.audioOutput => audioOutputs,
    },
    systemFirst: choice.systemAudioFirst && kind != CallDeviceKind.videoInput,
  );
}

class CallMediaState {
  final CallMediaPhase phase;

  /// Why the media failed, or while [CallMediaPhase.reconnecting], why the
  /// last attempt did not get through.
  final CallMediaFailure? failure;

  /// The room's call as Rust last told of it, `null` until it did.
  final CallSession? session;

  /// `false` while media goes to the SFU unencrypted, as in a call of an
  /// unencrypted room, which the user should be warned of: whether the
  /// connection made or being made encrypts, or without one, whether one
  /// would. `null` until the session told.
  final bool? encrypted;

  /// The SFU media goes through, which learns the user's address.
  final Uri? sfu;
  final CallMediaLocal local;

  /// The other devices in the call: members in the order they joined, then
  /// media no member claims.
  final List<CallMediaParticipant> participants;
  final CallMediaDevices devices;

  const CallMediaState({
    required this.phase,
    this.failure,
    this.session,
    this.encrypted,
    this.sfu,
    this.local = const CallMediaLocal(),
    this.participants = const [],
    required this.devices,
  });
}

// Short, as every wait before connecting again, see AGENTS.md: the SFU
// tells nothing of when it is back, and nothing waits for longer than the
// server asked, which the token's request already waits out.
const _firstReconnectDelay = Duration(seconds: 1);
const _maxReconnectDelay = Duration(seconds: 10);

/// The media of the call of [roomId]. [start] it to follow the call; it
/// connects whenever this device is in the call, also when it was before,
/// as after a hot restart, and disconnects when it is no longer.
class CallMediaController {
  CallMediaController({
    required this.roomId,
    required this._link,
    CallMediaEngine? engine,
    CallMediaRoomFactory? rooms,
    CallDeviceCatalog? devices,
    CallDeviceChoice? choice,
    @visibleForTesting Duration firstReconnectDelay = _firstReconnectDelay,
    CameraPortal? cameraPortal,
    ScreenSharePlatform? screenSharing,
    ScreenShareSourceCatalog? screenSources,
  }) : _firstDelay = firstReconnectDelay,
       _reconnectDelay = firstReconnectDelay,
       _engine = engine ?? CallMediaEngine.instance,
       _rooms = rooms ?? createLiveKitCallMediaRoom,
       _catalog =
           devices ??
           WebRtcDeviceCatalog(
             cameraPortal: cameraPortal ?? NativeCameraPortal.native,
           ),
       _cameraPortal = cameraPortal ?? NativeCameraPortal.native,
       screenSharing = screenSharing ?? ScreenSharePlatform.current,
       _screenSources = screenSources ?? const WebRtcScreenShareSources(),
       _state = ValueNotifier(
         CallMediaState(
           phase: CallMediaPhase.idle,
           devices: CallMediaDevices(
             choice: choice ?? CallDeviceChoice.platform,
           ),
         ),
       );

  final String roomId;
  final CallSessionLink _link;
  final CallMediaEngine _engine;
  final CallMediaRoomFactory _rooms;
  final CallDeviceCatalog _catalog;
  final CameraPortal? _cameraPortal;

  /// What sharing the screen can do here.
  final ScreenSharePlatform screenSharing;
  final ScreenShareSourceCatalog _screenSources;
  final ValueNotifier<CallMediaState> _state;
  final Duration _firstDelay;

  ValueListenable<CallMediaState> get state => _state;

  StreamSubscription<CallSession>? _sessions;
  CallSession? _session;
  var _phase = CallMediaPhase.idle;
  CallMediaFailure? _failure;

  var _microphoneWanted = true;
  var _cameraWanted = false;
  var _microphoneFailed = false;
  var _cameraFailed = false;
  var _screenShareFailed = false;
  var _screenShareDenied = false;

  /// Changes with each share asked for or ended, so that a start that fails
  /// after it is no longer wanted tells nothing.
  var _screenShareAttempt = 0;

  /// The room a share was started on and not stopped since.
  CallMediaRoom? _screenShareRoom;

  /// The camera that was captured from went away and the one to switch to
  /// could not be captured from, so the room captures from none though the
  /// camera is wanted. Capturing again, or turning the camera off, ends it.
  var _cameraLost = false;

  /// Whether WebRTC lists the cameras while the camera is on, which in a
  /// sandbox it does only once the user allowed them and while the portal's
  /// PipeWire connection lasts. Each time the camera is turned on the portal
  /// is asked again, which only takes a moment once the user allowed the
  /// cameras, and connects anew where the connection was lost.
  var _camerasReady = false;
  CameraRequest? _cameraRequest;

  CallMediaLease? _lease;
  StreamSubscription<void>? _deviceChanges;
  var _devices = const <MediaDevice>[];
  var _listed = false;

  /// What the user chose, by kind.
  final _preferred = <CallDeviceKind, MediaDevice>{};

  /// What the call uses for each kind in [_preferred].
  final _inUse = <CallDeviceKind, MediaDevice>{};

  /// The camera the room was told to capture from in place of one nobody
  /// chose that went away, which choosing one ends. Without one, and
  /// without a chosen one, the room captures from the first camera listed.
  MediaDevice? _cameraStandIn;

  CallMediaRoom? _room;

  /// Whether the room made or being made encrypts, `null` without one.
  bool? _roomEncrypted;
  CallToken? _token;
  StreamSubscription<CallMediaRoomEvent>? _roomEvents;
  CallMediaKeyFeed? _keyFeed;
  final _unverified = <String, bool>{};

  /// A connection that got through is made again whenever it is lost, for
  /// as long as this device is in the call; one that did not is not tried
  /// again by itself.
  var _mayReconnect = false;

  /// The wait before the next attempt to connect again, which [retry] ends.
  Timer? _nextAttempt;
  Duration _reconnectDelay;

  /// Changes each time the connection being made or held is given up, so
  /// that the steps of one still under way stop at their next await.
  var _connection = 0;

  /// [leave] was called, so that a session saying this device is still in
  /// the call does not connect it again meanwhile.
  var _leaving = false;
  var _disposed = false;
  Future<void> _queue = Future.value();

  Future<void> start() async {
    final sessions = _link.sessions
        .where((session) => session.roomId == roomId)
        .listen(_onSession);
    _sessions = sessions;
    // Changes told of while the session loads are newer than it.
    sessions.pause();
    try {
      _onSession(await _link.session(roomId));
    } finally {
      sessions.resume();
    }
  }

  /// Joins the call, sending what is asked for once connected. Answering a
  /// call never turns the camera on by itself (MSC4196), so [camera] is the
  /// caller's to decide.
  Future<void> join(
    CallIntent intent, {
    bool microphone = true,
    bool camera = false,
  }) async {
    if (_disposed) return;
    _microphoneWanted = microphone;
    _cameraWanted = camera;
    _camerasReady = false;
    _leaving = false;
    _askForCameras();
    _publish();
    await _link.join(roomId, intent);
  }

  /// Leaves the call, then the SFU. Nothing more is captured or connected
  /// from the moment this is called, but the room stays until the membership
  /// is gone: leaving the SFU first sends the delayed leave the JWT service
  /// holds, and Rust would publish the membership again before its own leave.
  Future<void> leave() async {
    _leaving = true;
    _giveUpCameraRequest();
    _connection++;
    _cancelNextAttempt();
    try {
      await _link.leave(roomId);
    } finally {
      await _abandon();
      await _serialized(() async {
        await _closeMedia();
        _setPhase(CallMediaPhase.idle);
      });
    }
  }

  /// Tries again after [CallMediaPhase.failed], or while reconnecting,
  /// makes the next attempt now.
  /// A retry asked for before the call was left, or before the connection
  /// it was asked for was given up, makes none.
  Future<void> retry() {
    final connection = _connection;
    return _serialized(() async {
      if (!_current(connection) || !_inCall) return;
      if (_nextAttempt?.isActive ?? false) return _connect(again: true);
      if (_phase != CallMediaPhase.failed) return;
      _setPhase(CallMediaPhase.idle);
      await _follow();
    });
  }

  /// What the user wants holds from now on, also for a connection being
  /// made meanwhile, which captures only once it got through; only the
  /// capture waits its turn.
  Future<void> setMicrophoneEnabled(bool enabled) {
    if (_disposed) return Future.value();
    _microphoneWanted = enabled;
    _microphoneFailed = false;
    _publish();
    return _serialized(() async {
      final room = _connectedRoom;
      if (room != null) await _captureMicrophone(room, _connection);
    });
  }

  Future<void> setCameraEnabled(bool enabled) {
    if (_disposed) return Future.value();
    _cameraWanted = enabled;
    if (!enabled) {
      _giveUpCameraRequest();
      _camerasReady = false;
    }
    _cameraFailed = false;
    _askForCameras();
    _publish();
    return _serialized(() async {
      final room = _connectedRoom;
      if (room != null) await _captureCamera(room, _connection);
    });
  }

  /// Asks for the cameras where the user must allow them first, once the
  /// camera is wanted. The answer is not waited for here, as the user takes
  /// their time and the queue must not: the camera is captured once it
  /// comes.
  void _askForCameras() {
    if (!_cameraWanted || _camerasReady || _cameraRequest != null) return;
    if (_disposed) return;
    final request = _cameraPortal?.ask();
    if (request == null) {
      _camerasReady = true;
      return;
    }
    _cameraRequest = request;
    unawaited(
      request.answered.then(
        (access) => _serialized(() => _camerasAnswered(request, access)),
      ),
    );
  }

  Future<void> _camerasAnswered(
    CameraRequest request,
    CameraAccess access,
  ) async {
    if (!identical(request, _cameraRequest) || _disposed) return;
    _cameraRequest = null;
    if (access != CameraAccess.allowed) {
      _cameraFailed = true;
      _publish();
      return;
    }
    _camerasReady = true;
    await _devicesChanged();
    final room = _connectedRoom;
    if (room != null) await _captureCamera(room, _connection);
    _publish();
  }

  void _giveUpCameraRequest() {
    _cameraRequest?.cancel();
    _cameraRequest = null;
  }

  /// Shares [source], one of [screenShareSources], or with `null` where the
  /// system asks, what the user picks there; or stops sharing. A share
  /// starts only on a connection there is, and ends with it: the user
  /// agreed to share on that one.
  ///
  /// Not in the queue, as the system may ask what to share for as long as
  /// the user likes, and leaving must not wait for that. The room releases
  /// a share that comes after it was given up.
  Future<void> setScreenShareEnabled(bool enabled, {String? source}) async {
    if (_disposed) return;
    final attempt = ++_screenShareAttempt;
    _screenShareFailed = false;
    _screenShareDenied = false;
    _publish();
    final room = enabled
        ? (_phase == CallMediaPhase.connected ? _room : null)
        : _connectedRoom;
    if (room == null || !screenSharing.supported) return;
    _screenShareRoom = enabled ? room : null;
    try {
      await room.setScreenShareEnabled(
        enabled,
        source: source,
        audio: screenSharing.systemAudio,
      );
    } on CallCaptureException catch (error) {
      if (enabled && attempt == _screenShareAttempt && identical(room, _room)) {
        _screenShareFailed = true;
        _screenShareDenied = error.cause is ScreenShareDenied;
      }
    }
    _publish();
  }

  /// The system ended the share started on [room] for something that went
  /// wrong, which the user is told like a share that did not start.
  void _loseScreenShare(CallMediaRoom room, {required bool denied}) {
    if (!identical(room, _screenShareRoom)) return;
    _screenShareFailed = true;
    _screenShareDenied = denied;
    _publish();
  }

  /// A connection lost takes the share started on it along, also one the
  /// system still asks about, and nothing shares again by itself.
  void _endScreenShare(CallMediaRoom room) {
    if (!identical(room, _screenShareRoom)) return;
    _screenShareRoom = null;
    _screenShareAttempt++;
    _screenShareFailed = false;
    _screenShareDenied = false;
    unawaited(() async {
      try {
        await room.setScreenShareEnabled(false);
      } on CallCaptureException {
        // Stopping only releases what was captured.
      }
      _publish();
    }());
  }

  /// The screens and windows there are to share where the app asks which,
  /// none while not connected.
  Future<List<ScreenShareSource>> screenShareSources() async {
    if (_connectedRoom == null ||
        screenSharing.picker != ScreenSharePicker.app) {
      return const [];
    }
    return _screenSources.list();
  }

  /// Captures from, or plays to, [device] from now on, where
  /// [CallMediaDevices.choice] lets the call choose its kind.
  Future<void> useDevice(MediaDevice device) => _serialized(() async {
    final kind = CallDeviceKind.of(device);
    if (kind == null || !_mayChoose(kind)) return;
    _preferred[kind] = device;
    _inUse[kind] = device;
    if (kind == CallDeviceKind.videoInput) _cameraStandIn = null;
    _publish();
    await _tellRoom(device, _connection);
    _publish();
  });

  bool _mayChoose(CallDeviceKind kind) {
    final choice = _state.value.devices.choice;
    return switch (kind) {
      CallDeviceKind.audioInput => choice.audioInput,
      CallDeviceKind.audioOutput => choice.audioOutput,
      CallDeviceKind.videoInput => true,
    };
  }

  /// Ends the media, not the membership: [leave] for that.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _giveUpCameraRequest();
    await _sessions?.cancel();
    await _abandon();
    await _serialized(_closeMedia);
    _state.dispose();
  }

  CallMediaRoom? get _connectedRoom => switch (_phase) {
    CallMediaPhase.connected || CallMediaPhase.reconnecting => _room,
    _ => null,
  };

  bool get _inCall => !_leaving && _session?.own.state == OwnCallState.joined;

  bool _current(int connection) => connection == _connection && !_disposed;

  void _onSession(CallSession session) {
    _session = session;
    final made = _roomEncrypted;
    // Media of a call this device left, or unencrypted media of a call that
    // now encrypts, must not wait for the queue to stop. Leaving gives the
    // media up itself once the membership is gone.
    if (!_leaving &&
        made != null &&
        (!_inCall || made != session.mediaEncrypted)) {
      unawaited(_abandon());
    }
    _publish();
    unawaited(_serialized(_follow));
  }

  /// Gives up the connection being made or held at once: the room is
  /// disconnected now, and the steps of a connection under way stop at their
  /// next await. What is left to clean up is the queue's.
  Future<void> _abandon() async {
    _connection++;
    _cancelNextAttempt();
    await _room?.dispose();
  }

  void _cancelNextAttempt() {
    _nextAttempt?.cancel();
    _nextAttempt = null;
  }

  Future<void> _follow() async {
    if (_disposed || _leaving) return;
    if (!_inCall) {
      if (_lease != null || _room != null) await _closeMedia();
      if (_phase != CallMediaPhase.idle) _setPhase(CallMediaPhase.idle);
      return;
    }
    final made = _roomEncrypted;
    if (made != null && made != _session!.mediaEncrypted) {
      await _closeRoom();
      _setPhase(CallMediaPhase.idle);
    }
    if (_phase == CallMediaPhase.idle) await _connect();
  }

  /// Connects, or [again] after a connection that got through was lost,
  /// which keeps the user in the call meanwhile and tries until it gets
  /// through, as long as the SFU or the server that hands out its tokens
  /// cannot be reached.
  Future<void> _connect({bool again = false}) async {
    final connection = _connection;
    _cancelNextAttempt();
    if (again) {
      // The failure of the attempt before stays until one gets through.
      _phase = CallMediaPhase.reconnecting;
      _publish();
    } else {
      _setPhase(CallMediaPhase.connecting);
    }
    _mayReconnect = false;
    try {
      await _connectSteps(connection);
      _reconnectDelay = _firstDelay;
    } on Exception catch (error) {
      if (!_current(connection)) {
        if (_leaving) return;
        await _closeRoom();
        return _setPhase(CallMediaPhase.idle);
      }
      if (again && _unreachable(error)) {
        await _closeRoom();
        return _waitToReconnect();
      }
      await _fail(switch (error) {
        CallMediaUnavailable() => CallMediaFailure.noAudioService,
        HubException() || CallSfuRefused() => CallMediaFailure.session,
        CallSfuException() => CallMediaFailure.sfuUnreachable,
        _ => CallMediaFailure.media,
      });
    }
  }

  /// The SFU, or the server that hands out its tokens, could not be reached
  /// or answered with an error of its own, which may be over by the next
  /// attempt. A token either refuses is refused again.
  static bool _unreachable(Exception error) => switch (error) {
    CallSfuRefused() => false,
    CallSfuException() => true,
    HubException(:final code) => switch (code) {
      HubErrorCode.network ||
      HubErrorCode.timeout ||
      HubErrorCode.rateLimited ||
      HubErrorCode.server => true,
      _ => false,
    },
    _ => false,
  };

  void _waitToReconnect() {
    _failure = CallMediaFailure.sfuUnreachable;
    _publish();
    final delay = _reconnectDelay;
    final doubled = delay * 2;
    _reconnectDelay = doubled > _maxReconnectDelay
        ? _maxReconnectDelay
        : doubled;
    final connection = _connection;
    _nextAttempt = Timer(delay, () {
      _nextAttempt = null;
      unawaited(
        _serialized(() async {
          if (_current(connection) && _inCall) await _connect(again: true);
        }),
      );
    });
  }

  /// Each step's result is kept where cleaning up finds it before checking
  /// that the connection is still wanted.
  Future<void> _connectSteps(int connection) async {
    void check() {
      if (!_current(connection)) throw const _Abandoned();
    }

    final encrypted = _session!.mediaEncrypted;
    _roomEncrypted = encrypted;
    if (_lease == null) {
      _lease = await _engine.acquire();
      check();
      await _watchDevices();
      check();
    }
    final token = await _link.token(roomId);
    check();
    final room = await _rooms(
      encrypted: encrypted,
      devices: [..._inUse.values, ?_cameraStandIn],
    );
    _room = room;
    check();
    _token = token;
    _roomEvents = room.events.listen((event) => _onRoomEvent(room, event));
    await room.connect(token.url, token.jwt);
    check();
    if (encrypted) {
      final feed = _keyFeed = await CallMediaKeyFeed.start(
        roomId: roomId,
        updates: _link.keyUpdates,
        known: () => _link.keys(roomId),
        sink: (key) {
          final identity = key.participantIdentity;
          if (identity != null) {
            _unverified[identity] = key.unverifiedDevice;
            _publish();
          }
          return room.putKey(key, localIdentity: token.identity);
        },
      );
      check();
      unawaited(_watchKeyFeed(feed));
    }
    // An encrypted room sends a track only once the own key is in.
    await _captureMicrophone(room, connection);
    check();
    await _captureCamera(room, connection);
    check();
    _mayReconnect = true;
    _setPhase(CallMediaPhase.connected);
    unawaited(_tellMediaConnected());
  }

  /// A failure here leaves Rust's own delayed leave in charge, which needs
  /// nothing from Dart.
  Future<void> _tellMediaConnected() async {
    try {
      await _link.mediaConnected(roomId);
    } on HubException {
      return;
    }
  }

  /// Media keys that cannot be put in leave media that cannot be encrypted
  /// or decrypted.
  Future<void> _watchKeyFeed(CallMediaKeyFeed feed) async {
    try {
      await feed.failure;
    } on Object {
      await _serialized(() async {
        if (identical(feed, _keyFeed)) await _fail(CallMediaFailure.media);
      });
    }
  }

  /// A capture that fails for a connection given up meanwhile tells nothing
  /// about the device. One the user changed their mind about while it was
  /// under way is followed by what they want now.
  Future<void> _captureMicrophone(CallMediaRoom room, int connection) async {
    try {
      bool sent;
      do {
        sent = _microphoneWanted;
        await room.setMicrophoneEnabled(sent);
      } while (sent != _microphoneWanted && _current(connection));
    } on CallCaptureException {
      if (_current(connection)) _microphoneFailed = true;
    }
    _publish();
  }

  Future<void> _captureCamera(CallMediaRoom room, int connection) async {
    try {
      bool sent;
      do {
        // Captured once the user allowed the cameras.
        if (_cameraWanted && !_camerasReady) break;
        sent = _cameraWanted;
        await room.setCameraEnabled(sent);
        _cameraLost = false;
      } while (sent != _cameraWanted && _current(connection));
    } on CallCaptureException {
      if (_current(connection)) _cameraFailed = true;
    }
    _publish();
  }

  void _onRoomEvent(CallMediaRoom room, CallMediaRoomEvent event) {
    if (!identical(room, _room)) return;
    switch (event) {
      case CallMediaRoomChanged():
        _publish();
      case CallMediaRoomReconnecting():
        _endScreenShare(room);
        if (_phase == CallMediaPhase.connected) {
          _setPhase(CallMediaPhase.reconnecting);
        }
      case CallMediaRoomScreenShareLost(:final denied):
        _loseScreenShare(room, denied: denied);
      case CallMediaRoomReconnected():
        if (_phase == CallMediaPhase.reconnecting) {
          _setPhase(CallMediaPhase.connected);
        }
      case CallMediaRoomEnded(:final end):
        unawaited(_serialized(() => _onRoomEnded(room, end)));
    }
  }

  Future<void> _onRoomEnded(CallMediaRoom room, CallMediaRoomEnd end) async {
    if (!identical(room, _room)) return;
    if (!_inCall) {
      await _closeMedia();
      return _setPhase(CallMediaPhase.idle);
    }
    switch (end) {
      case CallMediaRoomEnd.replaced:
        await _fail(CallMediaFailure.replaced);
      case CallMediaRoomEnd.lost when _mayReconnect:
        await _closeRoom();
        await _connect(again: true);
      case CallMediaRoomEnd.lost:
        await _fail(CallMediaFailure.sfuUnreachable);
    }
  }

  Future<void> _fail(CallMediaFailure failure) async {
    await _closeMedia();
    _failure = failure;
    _phase = CallMediaPhase.failed;
    _publish();
  }

  Future<void> _closeRoom() async {
    final room = _room;
    _room = null;
    _roomEncrypted = null;
    _token = null;
    _mayReconnect = false;
    _screenShareFailed = false;
    _screenShareDenied = false;
    _screenShareRoom = null;
    _screenShareAttempt++;
    await _keyFeed?.stop();
    _keyFeed = null;
    await _roomEvents?.cancel();
    _roomEvents = null;
    _unverified.clear();
    await room?.dispose();
  }

  /// The lease goes last, once the room's peer connections are closed.
  Future<void> _closeMedia() async {
    _cancelNextAttempt();
    _reconnectDelay = _firstDelay;
    await _closeRoom();
    await _deviceChanges?.cancel();
    _deviceChanges = null;
    final lease = _lease;
    _lease = null;
    await lease?.release();
    _publish();
  }

  Future<void> _watchDevices() async {
    _deviceChanges = _catalog.changes.listen(
      (_) => unawaited(_serialized(_devicesChanged)),
    );
    _devices = await _catalog.list();
    _listed = true;
    _publish();
  }

  /// A chosen device that went away gives way to the first one left of its
  /// kind, which is what the system would pick, until it comes back. One
  /// standing in that goes away too gives way the same. Listing takes a
  /// while, in which the connection may be given up: the devices are still
  /// kept for the next room, but the room of that connection is told no more.
  Future<void> _devicesChanged() async {
    if (_lease == null) return;
    final connection = _connection;
    final before = _devices;
    _devices = await _catalog.list();
    for (final MapEntry(key: kind, value: preferred)
        in _preferred.entries.toList()) {
      final left = _ofKind(kind);
      MediaDevice? present(MediaDevice? device) =>
          left.where((each) => each.deviceId == device?.deviceId).firstOrNull;
      final target =
          present(preferred) ?? present(_inUse[kind]) ?? left.firstOrNull;
      if (target == null) {
        _inUse.remove(kind);
        continue;
      }
      if (target.deviceId == _inUse[kind]?.deviceId) continue;
      _inUse[kind] = target;
      await _tellRoom(target, connection);
    }
    await _leaveGoneCamera(before, connection);
    _publish();
  }

  /// A camera that cannot be switched to leaves the room without a picture
  /// and its camera off, which shows as a camera that failed, to be tried
  /// again by the user. The room of a connection given up meanwhile, which
  /// is disconnected already, is not told.
  Future<void> _tellRoom(MediaDevice device, int connection) async {
    final room = _room;
    if (room == null || !_current(connection)) return;
    try {
      await room.useDevice(device);
    } on CallCaptureException {
      if (!_current(connection)) return;
      _cameraFailed = true;
      _cameraLost = true;
    }
  }

  /// Nothing switches cameras as the system switches audio devices, so a
  /// camera nobody chose gives way like a chosen one when it goes away
  /// while it is captured from, yet without becoming the choice. With no
  /// camera left the camera is off as if the user turned it off, so that
  /// one plugged in later is not captured from unasked; so it is when the
  /// last cameras go after the one to switch to could not be captured from.
  /// Cameras that come or go while another one is captured from change
  /// nothing, and neither does a camera the room names otherwise than the
  /// catalog, which was never among [before]. A camera standing in that
  /// goes away while the camera is off gives way too, so that turning it on
  /// finds a camera.
  Future<void> _leaveGoneCamera(
    List<MediaDevice> before,
    int connection,
  ) async {
    final room = _current(connection) ? _connectedRoom : null;
    final capturing = room?.cameraDeviceId;
    bool Function(MediaDevice) named(String? deviceId) =>
        (device) =>
            device.kind == CallDeviceKind.videoInput.wire &&
            device.deviceId == deviceId;
    final cameras = _ofKind(CallDeviceKind.videoInput);
    final capturedWent =
        capturing != null &&
        before.any(named(capturing)) &&
        !cameras.any(named(capturing));
    final standIn = _cameraStandIn;
    final standInWent =
        standIn != null && !cameras.any(named(standIn.deviceId));
    final next = cameras.firstOrNull;
    if (next == null) {
      if (room == null || !(capturedWent || _cameraLost)) return;
      _cameraWanted = false;
      _camerasReady = false;
      _cameraFailed = false;
      return _captureCamera(room, connection);
    }
    if (!capturedWent && !standInWent) return;
    _cameraStandIn = next;
    await _tellRoom(next, connection);
  }

  void _setPhase(CallMediaPhase phase) {
    _phase = phase;
    if (phase != CallMediaPhase.failed) _failure = null;
    _publish();
  }

  void _publish() {
    if (_disposed) return;
    final session = _session;
    final room = _room;
    final local = room?.local;
    final token = _token;
    _state.value = CallMediaState(
      phase: _phase,
      failure: _failure,
      session: session,
      encrypted: _roomEncrypted ?? session?.mediaEncrypted,
      sfu: token == null ? null : Uri.tryParse(token.url),
      local: CallMediaLocal(
        microphoneWanted: _microphoneWanted,
        cameraWanted: _cameraWanted,
        microphoneOn:
            local != null && local.audioPublished && !local.audioMuted,
        cameraOn: local != null && local.videoPublished && !local.videoMuted,
        video: local?.video,
        screenShareOn:
            local != null &&
            local.screenSharePublished &&
            !local.screenShareMuted,
        microphoneFailed: _microphoneFailed,
        cameraFailed: _cameraFailed,
        screenShareFailed: _screenShareFailed,
        screenShareDenied: _screenShareDenied,
      ),
      participants: participantsOf(
        session?.participants ?? const [],
        room?.remoteParticipants ?? const [],
        _unverified,
      ),
      devices: CallMediaDevices(
        audioInputs: _ofKind(CallDeviceKind.audioInput),
        videoInputs: _ofKind(CallDeviceKind.videoInput),
        audioOutputs: _ofKind(CallDeviceKind.audioOutput),
        chosen: Map.unmodifiable(_inUse),
        inUse: Map.unmodifiable(_used(room)),
        choice: _state.value.devices.choice,
        listed: _listed,
      ),
    );
  }

  /// A kind nobody chose a device of uses the system's, and for cameras,
  /// which the system does not pick, the first one listed unless the room
  /// tells of another or was told another.
  Map<CallDeviceKind, MediaDevice> _used(CallMediaRoom? room) {
    final choice = _state.value.devices.choice;
    final cameras = _ofKind(CallDeviceKind.videoInput);
    MediaDevice? camera(String? deviceId) =>
        cameras.where((each) => each.deviceId == deviceId).firstOrNull;
    final unchosenCamera =
        camera(_cameraStandIn?.deviceId) ?? cameras.firstOrNull;
    final used = {
      if (choice.systemAudioFirst)
        for (final kind in const [
          CallDeviceKind.audioInput,
          CallDeviceKind.audioOutput,
        ])
          kind: ?_ofKind(kind).firstOrNull,
      CallDeviceKind.videoInput: ?unchosenCamera,
      ..._inUse,
    };
    final capturing = camera(room?.cameraDeviceId);
    if (capturing != null) used[CallDeviceKind.videoInput] = capturing;
    return used;
  }

  List<MediaDevice> _ofKind(CallDeviceKind kind) =>
      List.unmodifiable(_devices.where((device) => device.kind == kind.wire));

  Future<T> _serialized<T>(Future<T> Function() action) {
    final result = _queue.then((_) => action());
    _queue = result.then<void>((_) {}, onError: (_) {});
    return result;
  }
}

class _Abandoned implements Exception {
  const _Abandoned();
}

/// The other devices of a call: each member but this device, with the
/// media on the SFU under one of the identities it may use, then media no
/// member claims. [unverified] tells, by identity, whose last key came from
/// a device nobody vouches for.
@visibleForTesting
List<CallMediaParticipant> participantsOf(
  List<CallParticipant> members,
  List<CallMediaRoomParticipant> media,
  Map<String, bool> unverified,
) {
  final byIdentity = {for (final item in media) item.identity: item};
  final claimed = <String>{};
  CallMediaParticipant of(
    CallParticipant? member,
    String? identity,
    bool unverifiedDevice,
  ) {
    final found = identity == null ? null : byIdentity[identity];
    return CallMediaParticipant(
      member: member,
      identity: found?.identity,
      unverifiedDevice: unverifiedDevice,
      audioPublished: found?.audioPublished ?? false,
      audioMuted: found?.audioMuted ?? false,
      videoPublished: found?.videoPublished ?? false,
      videoMuted: found?.videoMuted ?? false,
      video: found?.video,
      screenSharePublished: found?.screenSharePublished ?? false,
      screenShareMuted: found?.screenShareMuted ?? false,
      screenShare: found?.screenShare,
      speaking: found?.speaking ?? false,
      undecryptable: found?.undecryptable ?? false,
    );
  }

  final participants = <CallMediaParticipant>[];
  for (final member in members) {
    if (member.isOwnDevice) continue;
    final identity = member.livekitIdentities
        .where(byIdentity.containsKey)
        .firstOrNull;
    if (identity != null) claimed.add(identity);
    participants.add(
      of(
        member,
        identity,
        member.livekitIdentities.any(
          (identity) => unverified[identity] ?? false,
        ),
      ),
    );
  }
  for (final item in media) {
    if (claimed.contains(item.identity)) continue;
    participants.add(
      of(null, item.identity, unverified[item.identity] ?? false),
    );
  }
  return participants;
}
