// A LiveKit participant made of the media pieces Meteor uses for calls
// (CallMediaEngine, the MatrixRTC key provider and livekit_client), driven
// over stdin and stdout with JSON lines so that scripts can put it into a
// call next to Element Call. Build it with
//
//   flutter build linux --debug -t tool/rtc/flutter_peer.dart
//
// Commands, one JSON object per line on stdin:
//   {"op": "start"}  takes a CallMediaLease, which starts WebRTC
//   {"op": "connect", "url", "jwt", "key", "keyIndex", "audio", "video"}
//       joins the SFU, with frame encryption under the base64 `key` at
//       `keyIndex` if a key is given, and publishes the microphone and the
//       camera as asked
//   {"op": "setKey", "participant", "key", "index"}  a remote participant's key
//   {"op": "mediaKey", "participantIdentity", "key", "index"}  a key as the
//       hub tells of it, put in as the app puts it in: a remote
//       participant's, or this device's own for a null identity
//   {"op": "stats", "id"}  what arrived from the remote tracks so far, and
//       the process's resident memory
//   {"op": "hangUp"}  disconnects and gives the lease back
//   {"op": "restart"}  forgets the lease and the engine without giving the
//       lease back, as a hot restart does, and goes on with a new engine
//   {"op": "leave"}  hangs up and exits
//
// Or as the app does it, through CallMediaController, with the call session
// that Rust would hand it given in the commands instead:
//   {"op": "follow", "session", "token", "keys", "microphone", "camera"}
//       a controller for the call of `session` (CallSessionData), which gets
//       `token` (CallTokenData) and the media keys `keys` (CallMediaKeyData)
//       when it asks, and sends what `microphone` and `camera` ask for; with
//       no `token` it waits for one when it asks. Each later time it asks,
//       as the hub would hand out a new token, it tells so (tokenWanted on
//       stdout) and waits for `token` or `tokenFailed`
//   {"op": "join", "intent", "microphone", "camera"}  joins through the
//       controller, as the app does when someone starts or answers a call
//   {"op": "token", "token", "keys"}  what the hub answers once joined
//   {"op": "tokenFailed", "code"}  the hub could not get a token, failing
//       with that HubErrorCode
//   {"op": "session", "session"}  the call session changed
//   {"op": "callMediaKey", "key"}  a new media key, as the hub tells of it
//   {"op": "microphone" | "camera", "enabled"}  turns it on or off
//   {"op": "useDevice", "deviceId"}  captures from that device, or plays to it
//   {"op": "leaveCall"}  leaves through the controller, which asks the hub
//       to leave (leaveCall on stdout) and waits for leftCall
//   {"op": "leftCall"}  the hub took the membership back
//

// Events on stdout: started (with `problem` if WebRTC could not start),
// connected, e2ee, stats, error, hungUp, restarted, left; for a controller
// also media (its state, each time it changes), mediaConnected, tokenWanted
// and leaveCall (what it asked of the session), and done (with the op). Anything else the process prints is
// not JSON and is to be ignored.
//
// Where a process has no stdin and stdout to speak of, as on Android, build it
// with --dart-define=RTC_PEER_CONTROL=host:port: it then connects there and
// speaks the same lines over that connection, such as one `adb reverse` forwards.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_engine.dart';
import 'package:meteor/services/call/call_media_key_feed.dart';
import 'package:meteor/services/call/call_session_link.dart';
import 'package:meteor/services/call/livekit_call_media_room.dart';
import 'package:meteor/services/call/matrix_rtc_key_provider.dart';
import 'package:meteor/services/native/hub.dart';

const _control = String.fromEnvironment('RTC_PEER_CONTROL');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SizedBox.shrink());
  if (_control.isEmpty) return _Peer(stdin, stdout).run();
  final separator = _control.lastIndexOf(':');
  final socket = await Socket.connect(
    _control.substring(0, separator),
    int.parse(_control.substring(separator + 1)),
  );
  await _Peer(socket, socket).run();
}

class _Peer {
  _Peer(this._commands, this._events);

  final Stream<List<int>> _commands;
  final IOSink _events;
  var _engine = CallMediaEngine();
  CallMediaLease? _lease;
  Room? _room;
  BaseKeyProvider? _keys;
  EventsListener<RoomEvent>? _listener;
  CallMediaController? _call;
  _ScriptedLink? _link;
  String? _lastMedia;

  Future<void> run() async {
    final lines = const LineSplitter().bind(utf8.decoder.bind(_commands));
    await for (final line in lines) {
      if (line.trim().isEmpty) continue;
      final command = jsonDecode(line) as Map<String, Object?>;
      try {
        await _handle(command);
      } catch (error) {
        _emit({'event': 'error', 'op': command['op'], 'error': '$error'});
      }
    }
    await _leave();
  }

  Future<void> _handle(Map<String, Object?> command) async {
    switch (command['op']) {
      case 'start':
        try {
          _lease ??= await _engine.acquire();
          _emit({'event': 'started'});
        } on CallMediaUnavailable catch (error) {
          _emit({'event': 'started', 'problem': error.problem.name});
        }
      case 'connect':
        await _connect(command);
      case 'setKey':
        await _keys!.setRawKey(
          base64.decode(command['key']! as String),
          participantId: command['participant']! as String,
          keyIndex: command['index']! as int,
        );
      case 'mediaKey':
        final room = _room!;
        final identity = room.localParticipant!.identity;
        await keyProviderSink(
          _keys!,
          localIdentity: identity,
          setOwnKeyIndex: (index) async => room.e2eeManager?.setKeyIndex(
            index,
            participantIdentity: identity,
          ),
        )(
          CallMediaKey(
            roomId: '',
            participantIdentity: command['participantIdentity'] as String?,
            index: command['index']! as int,
            key: command['key']! as String,
          ),
        );
        _emit({'event': 'mediaKey', 'index': command['index']});
      case 'stats':
        _emit({
          'event': 'stats',
          'id': command['id'],
          'tracks': await _stats(),
          'rss': ProcessInfo.currentRss,
        });
      case 'hangUp':
        await _hangUp();
        _emit({'event': 'hungUp'});
      case 'restart':
        _lease = null;
        _engine = CallMediaEngine();
        _emit({'event': 'restarted'});
      case 'leave':
        await _leave();
      case 'follow':
        await _follow(command);
      case 'session':
        _link!.tell(CallSession.fromJson(command['session']! as JsonMap));
        _emit({'event': 'done', 'op': 'session'});
      case 'callMediaKey':
        _link!.keyEvents.add(CallMediaKey.fromJson(command['key']! as JsonMap));
        _emit({'event': 'done', 'op': 'callMediaKey'});
      case 'microphone':
        await _call!.setMicrophoneEnabled(command['enabled']! as bool);
        _emit({'event': 'done', 'op': 'microphone'});
      case 'camera':
        await _call!.setCameraEnabled(command['enabled']! as bool);
        _emit({'event': 'done', 'op': 'camera'});
      case 'useDevice':
        final devices = _call!.state.value.devices;
        final device = [
          ...devices.audioInputs,
          ...devices.videoInputs,
          ...devices.audioOutputs,
        ].firstWhere((device) => device.deviceId == command['deviceId']);
        await _call!.useDevice(device);
        _emit({'event': 'done', 'op': 'useDevice'});
      case 'join':
        await _call!.join(
          CallIntent.values.byName(command['intent']! as String),
          microphone: command['microphone'] as bool? ?? true,
          camera: command['camera'] as bool? ?? false,
        );
        _emit({'event': 'done', 'op': 'join'});
      case 'token':
        _link!.give(
          CallToken.fromJson(command['token']! as JsonMap),
          _keysOf(command),
        );
        _emit({'event': 'done', 'op': 'token'});
      case 'tokenFailed':
        _link!.refuse(
          HubException(
            'no token',
            code: HubErrorCode.fromWire(command['code'] as String?),
          ),
        );
        _emit({'event': 'done', 'op': 'tokenFailed'});
      case 'leaveCall':
        // Not awaited: the leave waits for leftCall, a later command.
        unawaited(
          _call!.leave().then(
            (_) => _emit({'event': 'done', 'op': 'leaveCall'}),
            onError: (Object error) =>
                _emit({'event': 'error', 'op': 'leaveCall', 'error': '$error'}),
          ),
        );
      case 'leftCall':
        _link!.left.complete();
        _emit({'event': 'done', 'op': 'leftCall'});
      default:
        throw ArgumentError.value(command['op'], 'op');
    }
  }

  Future<void> _follow(Map<String, Object?> command) async {
    final session = CallSession.fromJson(command['session']! as JsonMap);
    final link = _ScriptedLink(session, _emit);
    final token = command['token'] as JsonMap?;
    if (token != null) link.give(CallToken.fromJson(token), _keysOf(command));
    _link = link;
    final call = CallMediaController(
      roomId: session.roomId,
      link: link,
      engine: _engine,
      rooms: ({required encrypted, required devices}) async {
        final made = await createLiveKitCallMediaRoom(
          encrypted: encrypted,
          devices: devices,
        ) as LiveKitCallMediaRoom;
        _room = made.room;
        return made;
      },
    );
    _call = call;
    call.state.addListener(() => _emitMedia(call.state.value));
    await call.setMicrophoneEnabled(command['microphone'] as bool? ?? true);
    await call.setCameraEnabled(command['camera'] as bool? ?? false);
    await call.start();
    _emit({'event': 'done', 'op': 'follow'});
  }

  void _emitMedia(CallMediaState state) {
    final media = jsonEncode({
      'event': 'media',
      'phase': state.phase.name,
      'failure': state.failure?.name,
      'encrypted': state.encrypted,
      'microphoneOn': state.local.microphoneOn,
      'cameraOn': state.local.cameraOn,
      'cameraWanted': state.local.cameraWanted,
      'participants': [
        for (final participant in state.participants)
          {
            'userId': participant.member?.userId,
            'deviceId': participant.member?.deviceId,
            'identity': participant.identity,
            'unverifiedDevice': participant.unverifiedDevice,
            'audioPublished': participant.audioPublished,
            'audioMuted': participant.audioMuted,
            'videoPublished': participant.videoPublished,
            'videoMuted': participant.videoMuted,
            'hasVideoTrack': participant.video != null,
            'undecryptable': participant.undecryptable,
          },
      ],
      'videoInputs': [
        for (final device in state.devices.videoInputs) device.deviceId,
      ],
      'audioInputs': [
        for (final device in state.devices.audioInputs) device.deviceId,
      ],
      'audioOutputs': [
        for (final device in state.devices.audioOutputs) device.deviceId,
      ],
      'chosen': {
        for (final MapEntry(:key, :value) in state.devices.chosen.entries)
          key.name: value.deviceId,
      },
      'inUse': {
        for (final MapEntry(:key, :value) in state.devices.inUse.entries)
          key.name: value.deviceId,
      },
    });
    // Speaking and the like change often and say nothing the tests want.
    if (media == _lastMedia) return;
    _lastMedia = media;
    _events.writeln(media);
  }

  Future<void> _connect(Map<String, Object?> command) async {
    _lease ??= await _engine.acquire();
    final key = command['key'] as String?;
    final keys = key == null ? null : await createMatrixRtcKeyProvider();
    _keys = keys;
    final room = Room(
      roomOptions: RoomOptions(
        e2eeOptions: keys == null ? null : E2EEOptions(keyProvider: keys),
      ),
    );
    _room = room;
    final listener = room.createListener();
    _listener = listener;
    listener.on<TrackE2EEStateEvent>((event) {
      _emit({
        'event': 'e2ee',
        'participant': event.participant.identity,
        'local': event.participant is LocalParticipant,
        'track': event.publication.sid,
        'state': event.state.name,
      });
    });
    await room.connect(
      command['url']! as String,
      command['jwt']! as String,
      connectOptions: const ConnectOptions(autoSubscribe: true),
    );
    final identity = room.localParticipant!.identity;
    if (keys != null) {
      // The publisher's cryptors take the key index that was set last when
      // they are made, so the own key goes in before anything is published.
      await keys.setRawKey(
        base64.decode(key!),
        participantId: identity,
        keyIndex: command['keyIndex'] as int? ?? 0,
      );
    }
    final local = room.localParticipant!;
    if (command['audio'] == true) await local.setMicrophoneEnabled(true);
    if (command['video'] == true) await local.setCameraEnabled(true);
    _emit({'event': 'connected', 'identity': identity});
  }

  Future<List<Map<String, Object?>>> _stats() async {
    final tracks = <Map<String, Object?>>[];
    for (final participant
        in _room?.remoteParticipants.values ?? const <RemoteParticipant>[]) {
      for (final publication in participant.trackPublications.values) {
        final receiver = publication.track?.receiver;
        if (receiver == null) continue;
        for (final report in await receiver.getStats()) {
          if (report.type != 'inbound-rtp') continue;
          final values = report.values;
          tracks.add({
            'from': participant.identity,
            'kind': values['kind'],
            'packetsReceived': values['packetsReceived'],
            'framesDecoded': values['framesDecoded'],
            'totalAudioEnergy': values['totalAudioEnergy'],
            'totalSamplesReceived': values['totalSamplesReceived'],
            'concealedSamples': values['concealedSamples'],
          });
        }
      }
    }
    return tracks;
  }

  Future<void> _hangUp() async {
    final call = _call;
    _call = null;
    _link = null;
    if (call != null) {
      await call.dispose();
      _room = null;
    }
    await _listener?.dispose();
    await _room?.disconnect();
    await _room?.dispose();
    await _keys?.keyProvider.dispose();
    _listener = null;
    _room = null;
    _keys = null;
    await _lease?.release();
    _lease = null;
  }

  Future<void> _leave() async {
    await _hangUp();
    _emit({'event': 'left'});
    await _events.flush();
    exit(0);
  }

  void _emit(Map<String, Object?> event) => _events.writeln(jsonEncode(event));

  List<CallMediaKey> _keysOf(Map<String, Object?> command) => [
    for (final key in command['keys'] as List<Object?>? ?? const [])
      CallMediaKey.fromJson(key! as JsonMap),
  ];
}

/// The call session as the commands tell of it.
class _ScriptedLink implements CallSessionLink {
  _ScriptedLink(this._session, this._emit);

  CallSession _session;
  var _joined = Completer<(CallToken, List<CallMediaKey>)>();
  var _asked = false;
  final left = Completer<void>();
  final void Function(Map<String, Object?>) _emit;
  final _sessions = StreamController<CallSession>.broadcast();
  final keyEvents = StreamController<CallMediaKey>.broadcast();

  void give(CallToken token, List<CallMediaKey> keys) =>
      _joined.complete((token, keys));

  void refuse(HubException error) => _joined.completeError(error);

  void tell(CallSession session) {
    _session = session;
    _sessions.add(session);
  }

  @override
  Future<CallSession> session(String roomId) async => _session;

  @override
  Stream<CallSession> get sessions => _sessions.stream;

  @override
  Future<void> join(String roomId, CallIntent intent) async =>
      _emit({'event': 'joinCall', 'intent': intent.name});

  @override
  Future<void> leave(String roomId) async {
    _emit({'event': 'leaveCall'});
    await left.future;
  }

  @override
  Future<CallToken> token(String roomId) async {
    if (_asked) {
      _joined = Completer();
      _emit({'event': 'tokenWanted'});
    }
    _asked = true;
    return (await _joined.future).$1;
  }

  @override
  Future<List<CallMediaKey>> keys(String roomId) async =>
      (await _joined.future).$2;

  @override
  Stream<CallMediaKey> get keyUpdates => keyEvents.stream;

  @override
  Future<void> mediaConnected(String roomId) async =>
      _emit({'event': 'mediaConnected'});
}
