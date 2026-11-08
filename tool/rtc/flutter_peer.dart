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
// Events on stdout: started (with `problem` if WebRTC could not start),
// connected, e2ee, stats, error, hungUp, restarted, left. Anything else the process prints is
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
import 'package:meteor/services/call/call_media_engine.dart';
import 'package:meteor/services/call/call_media_key_feed.dart';
import 'package:meteor/services/call/matrix_rtc_key_provider.dart';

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
      default:
        throw ArgumentError.value(command['op'], 'op');
    }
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
}
