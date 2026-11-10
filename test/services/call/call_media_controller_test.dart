import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:livekit_client/livekit_client.dart' show MediaDevice;
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';
import 'package:meteor/services/call/call_media_engine.dart';
import 'package:meteor/services/call/call_media_guard_record.dart';
import 'package:meteor/services/call/call_media_room.dart';
import 'package:meteor/services/call/call_session_link.dart';
import 'package:meteor/services/call/camera_portal.dart';
import 'package:meteor/services/call/pulse_audio_probe.dart';
import 'package:meteor/services/native/hub.dart';

const room = '!call:x';
const ownIdentity = 'own-identity';

/// Element Call in `matrix_2_0` mode: the hashed identity of its membership.
const hashed = 'hashed-ec';

/// Element Call through a JWT service (`legacy`): user and device.
const legacy = '@ec:x:ECDEVICE';

CallParticipant member(
  String userId, {
  String deviceId = 'DEV',
  List<String> identities = const [],
  bool own = false,
}) => CallParticipant(
  userId: userId,
  deviceId: deviceId,
  memberId: '$userId/$deviceId',
  intent: CallIntent.video,
  livekitIdentities: identities,
  isOwnDevice: own,
  joinedAt: DateTime(2026),
);

CallSession session({
  OwnCallState own = OwnCallState.joined,
  bool encrypted = true,
  List<CallParticipant> participants = const [],
}) => CallSession(
  roomId: room,
  slot: const CallSlot(status: CallSlotStatus.open, canOpen: false),
  mediaEncrypted: encrypted,
  participants: [
    member('@me:x', identities: [ownIdentity], own: true),
    ...participants,
  ],
  own: OwnCall(state: own),
  canJoin: true,
  membership: const CallMembership(
    mayPublish: true,
    membersMayPublish: true,
    canOpenToMembers: false,
  ),
);

CallMediaKey key(int index, {String? identity, bool unverified = false}) =>
    CallMediaKey(
      roomId: room,
      participantIdentity: identity,
      index: index,
      key: 'a2V5$index',
      unverifiedDevice: unverified,
    );

class FakeLink implements CallSessionLink {
  FakeLink(this.current, this.log);

  CallSession current;
  final List<String> log;
  final sessionUpdates = StreamController<CallSession>.broadcast();
  final keyEvents = StreamController<CallMediaKey>.broadcast();
  List<CallMediaKey> known = [];
  HubException? tokenError;
  HubException? keysError;
  Completer<void>? tokenGate;
  Completer<void>? leaveGate;
  var tokens = 0;

  void tell(CallSession session) {
    current = session;
    sessionUpdates.add(session);
  }

  @override
  Future<CallSession> session(String roomId) async => current;

  @override
  Stream<CallSession> get sessions => sessionUpdates.stream;

  @override
  Future<void> join(String roomId, CallIntent intent) async =>
      log.add('join ${intent.name}');

  @override
  Future<void> leave(String roomId) async {
    log.add('leave');
    await leaveGate?.future;
    log.add('left');
  }

  @override
  Future<CallToken> token(String roomId) async {
    await tokenGate?.future;
    final error = tokenError;
    if (error != null) throw error;
    tokens++;
    return CallToken(
      url: 'ws://sfu.test',
      jwt: 'jwt$tokens',
      identity: ownIdentity,
      livekitRoom: 'lk',
    );
  }

  @override
  Future<List<CallMediaKey>> keys(String roomId) async {
    log.add('keys');
    final error = keysError;
    if (error != null) throw error;
    return known;
  }

  @override
  Stream<CallMediaKey> get keyUpdates => keyEvents.stream;

  @override
  Future<void> mediaConnected(String roomId) async => log.add('mediaConnected');
}

class FakeRoom implements CallMediaRoom {
  FakeRoom(this.log, {required this.encrypted, required this.devices});

  final List<String> log;
  final bool encrypted;
  final List<MediaDevice> devices;
  final events_ = StreamController<CallMediaRoomEvent>.broadcast(sync: true);
  var remote = <CallMediaRoomParticipant>[];
  CallMediaRoomParticipant? local_;
  CallSfuException? connectError;
  var cameraFails = false;
  var disposed = false;
  Completer<void>? connectGate;
  Completer<void>? microphoneGate;
  int? refusedKeyIndex;

  void change(List<CallMediaRoomParticipant> participants) {
    remote = participants;
    events_.add(const CallMediaRoomChanged());
  }

  void end(CallMediaRoomEnd end) => events_.add(CallMediaRoomEnded(end));

  @override
  Stream<CallMediaRoomEvent> get events => events_.stream;

  @override
  Future<void> connect(String url, String jwt) async {
    log.add('connect $url $jwt');
    await connectGate?.future;
    if (disposed) throw const CallSfuException('disconnected');
    final error = connectError;
    if (error != null) throw error;
    local_ = CallMediaRoomParticipant(identity: ownIdentity);
  }

  @override
  List<CallMediaRoomParticipant> get remoteParticipants => remote;

  @override
  CallMediaRoomParticipant? get local => local_;

  @override
  Future<void> putKey(CallMediaKey key, {required String localIdentity}) async {
    if (key.index == refusedKeyIndex) throw const FormatException('refused');
    log.add(
      'key ${key.participantIdentity ?? 'own:$localIdentity'} ${key.index}',
    );
  }

  @override
  Future<void> setMicrophoneEnabled(bool enabled) async {
    await microphoneGate?.future;
    if (disposed) throw const CallCaptureException('disconnected');
    log.add('microphone $enabled');
    final local = local_!;
    local_ = CallMediaRoomParticipant(
      identity: local.identity,
      audioPublished: local.audioPublished || enabled,
      audioMuted: !enabled,
      videoPublished: local.videoPublished,
      videoMuted: local.videoMuted,
    );
  }

  @override
  Future<void> setCameraEnabled(bool enabled) async {
    if (disposed) throw const CallCaptureException('disconnected');
    log.add('camera $enabled');
    if (enabled && cameraFails) {
      throw const CallCaptureException('in use');
    }
    final local = local_!;
    local_ = CallMediaRoomParticipant(
      identity: local.identity,
      audioPublished: local.audioPublished,
      audioMuted: local.audioMuted,
      videoPublished: local.videoPublished || enabled,
      videoMuted: !enabled,
    );
  }

  @override
  Future<void> useDevice(MediaDevice device) async =>
      log.add('use ${device.kind} ${device.deviceId}');

  @override
  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    log.add('dispose');
    await events_.close();
  }
}

class FakeRecord implements CallMediaGuardRecord {
  String? id;

  @override
  String? swap(String? id) {
    final previous = this.id;
    this.id = id;
    return previous;
  }
}

class FakeGuards implements AudioDeviceGuards {
  FakeGuards(this.log);

  final List<String> log;
  var made = 0;

  @override
  Future<String> open() async {
    log.add('lease');
    return 'guard${++made}';
  }

  @override
  Future<void> close(String id) async => log.add('release $id');
}

class FakeCatalog implements CallDeviceCatalog {
  var devices = <MediaDevice>[];
  final changed = StreamController<void>.broadcast();
  Completer<void>? listGate;

  void replace(List<MediaDevice> now) {
    devices = now;
    changed.add(null);
  }

  @override
  Future<List<MediaDevice>> list() async {
    await listGate?.future;
    return devices;
  }

  @override
  Stream<void> get changes => changed.stream;
}

class FakeCameraRequest implements CameraRequest {
  final answer = Completer<CameraAccess>();
  var cancelled = false;

  @override
  Future<CameraAccess> get answered => answer.future;

  @override
  void cancel() => cancelled = true;
}

/// A sandbox's portal: each question waits for the test to answer it.
class FakeCameraPortal implements CameraPortal {
  final asked = <FakeCameraRequest>[];

  @override
  CameraRequest? ask() {
    final request = FakeCameraRequest();
    asked.add(request);
    return request;
  }

  @override
  Stream<void> get changes => const Stream.empty();

  @override
  Future<void>? get questionAnswered => null;
}

const mic1 = MediaDevice('mic1', 'Mic 1', 'audioinput', null);
const mic2 = MediaDevice('mic2', 'Mic 2', 'audioinput', null);
const cam1 = MediaDevice('cam1', 'Cam 1', 'videoinput', null);
const cam2 = MediaDevice('cam2', 'Cam 2', 'videoinput', null);
const mic3 = MediaDevice('mic3', 'Mic 3', 'audioinput', null);
const out1 = MediaDevice('out1', 'Out 1', 'audiooutput', null);

class Harness {
  Harness({
    CallSession? initial,
    this.noAudio = false,
    Duration reconnectDelay = shortReconnectDelay,
    CallDeviceChoice choice = const CallDeviceChoice(
      audioInput: true,
      audioOutput: true,
    ),
    CameraPortal? cameraPortal,
  }) {
    link = FakeLink(initial ?? session(own: OwnCallState.idle), log);
    controller = CallMediaController(
      roomId: room,
      link: link,
      engine: CallMediaEngine(
        needsPulseAudio: true,
        probePulseAudio: () async =>
            noAudio ? PulseAudioProblem.noServer : null,
        guards: FakeGuards(log),
        record: record,
      ),
      rooms: ({required encrypted, required devices}) async {
        final made = FakeRoom(log, encrypted: encrypted, devices: devices)
          ..connectError =
              sfuError ?? (failConnect ? const CallSfuException('down') : null)
          ..connectGate = gateConnect ? Completer() : null
          ..microphoneGate = gateMicrophone ? Completer() : null;
        rooms.add(made);
        log.add('room encrypted=$encrypted');
        return made;
      },
      devices: catalog,
      choice: choice,
      firstReconnectDelay: reconnectDelay,
      cameraPortal: cameraPortal,
    );
  }

  /// Short enough for tests to see the controller try again by itself.
  static const shortReconnectDelay = Duration(milliseconds: 20);

  late final FakeLink link;
  final log = <String>[];
  final rooms = <FakeRoom>[];
  final record = FakeRecord();
  final catalog = FakeCatalog();
  bool noAudio;
  var failConnect = false;
  CallSfuException? sfuError;
  var gateConnect = false;
  var gateMicrophone = false;
  late final CallMediaController controller;

  FakeRoom get room_ => rooms.last;
  CallMediaState get state => controller.state.value;

  /// Waits for the controller's state to satisfy [wanted].
  Future<CallMediaState> until(bool Function(CallMediaState) wanted) {
    if (wanted(state)) return Future.value(state);
    final done = Completer<CallMediaState>();
    void check() {
      if (!done.isCompleted && wanted(state)) done.complete(state);
    }

    controller.state.addListener(check);
    return done.future.whenComplete(
      () => controller.state.removeListener(check),
    );
  }

  /// Waits for [line] in the log, for steps that publish no state.
  Future<void> logged(String line) async {
    while (!log.contains(line)) {
      await pumpEventQueue(times: 1);
    }
  }

  Future<CallMediaState> connected() =>
      until((state) => state.phase == CallMediaPhase.connected);
}

void main() {
  group('participants', () {
    test('each member but this device has the media of the identity it '
        'shows up under, in either form', () {
      final members = [
        member('@me:x', identities: [ownIdentity], own: true),
        member('@ec2:x', identities: [hashed]),
        member('@ec:x', deviceId: 'ECDEVICE', identities: ['other', legacy]),
        member('@quiet:x', identities: ['not-there']),
      ];
      final media = [
        const CallMediaRoomParticipant(
          identity: legacy,
          audioPublished: true,
          videoPublished: true,
          videoMuted: true,
          speaking: true,
        ),
        const CallMediaRoomParticipant(identity: hashed, audioPublished: true),
        const CallMediaRoomParticipant(identity: 'stranger'),
      ];

      final participants = participantsOf(members, media, {legacy: true});

      expect(
        [
          for (final p in participants)
            '${p.member?.userId} ${p.identity} ${p.unverifiedDevice} '
                '${p.hasAudio} ${p.hasVideo} ${p.speaking}',
        ],
        [
          '@ec2:x $hashed false true false false',
          '@ec:x $legacy true true false true',
          '@quiet:x null false false false false',
          'null stranger false false false false',
        ],
      );
    });

    test('a member is unverified by the key of any of its identities, also '
        'before its media arrives', () {
      final participants = participantsOf(
        [
          member('@ec:x', identities: [hashed, legacy]),
        ],
        const [],
        {legacy: true},
      );

      expect(participants.single.unverifiedDevice, isTrue);
      expect(participants.single.identity, isNull);
    });
  });

  group('lifecycle', () {
    test('joining connects once Rust has this device in the call, with the '
        'keys in before anything is published', () async {
      final h = Harness()..link.known = [key(3), key(0, identity: hashed)];
      await h.controller.start();
      expect(h.state.phase, CallMediaPhase.idle);
      expect(h.rooms, isEmpty);

      await h.controller.join(CallIntent.video, camera: true);
      h.link.tell(session(own: OwnCallState.joining));
      h.link.tell(
        session(
          participants: [
            member('@ec:x', identities: [hashed]),
          ],
        ),
      );
      final state = await h.connected();

      expect(h.log, [
        'join video',
        'lease',
        'room encrypted=true',
        'connect ws://sfu.test jwt1',
        'keys',
        'key own:$ownIdentity 3',
        'key $hashed 0',
        'microphone true',
        'camera true',
        'mediaConnected',
      ]);
      expect(state.encrypted, isTrue);
      expect(state.sfu, Uri.parse('ws://sfu.test'));
      expect(state.local.microphoneOn, isTrue);
      expect(state.local.cameraOn, isTrue);
      expect(state.participants.single.member?.userId, '@ec:x');
    });

    test('keys told of later go in, and say whose device is '
        'unverified', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      h.link.keyEvents.add(key(1, identity: legacy, unverified: true));
      h.link.keyEvents.add(key(4));
      h.room_.change([const CallMediaRoomParticipant(identity: legacy)]);
      h.link.tell(
        session(
          participants: [
            member('@ec:x', identities: [legacy]),
          ],
        ),
      );
      final state = await h.until(
        (state) => state.participants.firstOrNull?.unverifiedDevice ?? false,
      );
      await pumpEventQueue();

      expect(
        h.log,
        containsAllInOrder(['key $legacy 1', 'key own:$ownIdentity 4']),
      );
      expect(state.participants.single.identity, legacy);
    });

    test('the media of an unencrypted room goes without keys, which the '
        'state tells', () async {
      final h = Harness(initial: session(encrypted: false));
      await h.controller.start();
      final state = await h.connected();

      expect(state.encrypted, isFalse);
      expect(h.log, isNot(contains('keys')));
      expect(h.rooms.single.encrypted, isFalse);
    });

    test('a device already in the call, as after a hot restart, connects '
        'and closes the guard the last engine left', () async {
      final h = Harness(initial: session());
      h.record.id = 'left-over';
      await h.controller.start();
      await h.connected();

      expect(h.log.take(2), ['release left-over', 'lease']);
    });

    test('leaving takes the membership back before the media leaves the SFU, '
        'whose going would send the delayed leave the JWT service holds, and '
        'gives the lease back', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();
      h.link.leaveGate = Completer();

      final leaving = h.controller.leave();
      await pumpEventQueue();
      h.link.tell(session(own: OwnCallState.leaving));
      await pumpEventQueue();
      expect(h.room_.disposed, isFalse);
      expect(h.log.last, 'leave');

      h.link.leaveGate!.complete();
      await leaving;

      expect(h.log.skipWhile((line) => line != 'leave'), [
        'leave',
        'left',
        'dispose',
        'release guard1',
      ]);
      expect(h.state.phase, CallMediaPhase.idle);
    });

    test('a call that ends elsewhere ends the media', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      h.link.tell(session(own: OwnCallState.ended));
      await h.until((state) => state.phase == CallMediaPhase.idle);
      await h.until((_) => h.log.last == 'release guard1');

      expect(h.room_.disposed, isTrue);
    });

    test('a lost connection is made again with a new token, sending what '
        'the user asked for and keeping the lease', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.controller.setCameraEnabled(true);
      await h.connected();
      final first = h.room_;
      final phases = <CallMediaPhase>[];
      h.controller.state.addListener(
        () => phases.add(h.controller.state.value.phase),
      );

      first.end(CallMediaRoomEnd.lost);
      final state = await h.until(
        (state) =>
            state.phase == CallMediaPhase.connected && h.rooms.length == 2,
      );

      expect(first.disposed, isTrue);
      expect(phases, isNot(contains(CallMediaPhase.connecting)));
      expect(phases, contains(CallMediaPhase.reconnecting));
      expect(h.log.where((line) => line.startsWith('connect')), [
        'connect ws://sfu.test jwt1',
        'connect ws://sfu.test jwt2',
      ]);
      final sent = h.log
          .skipWhile((line) => line != 'connect ws://sfu.test jwt2')
          .where((line) => !line.startsWith('key'));
      expect(sent, [
        'connect ws://sfu.test jwt2',
        'microphone true',
        'camera true',
        'mediaConnected',
      ]);
      expect(state.local.microphoneOn, isTrue);
      expect(state.local.cameraOn, isTrue);
      expect(h.log.where((line) => line == 'lease'), hasLength(1));
      expect(h.log.where((line) => line.startsWith('release')), isEmpty);
    });

    test('every lost connection is made again, not only the first', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      for (final rooms in [2, 3]) {
        h.room_.end(CallMediaRoomEnd.lost);
        await h.until(
          (state) =>
              state.phase == CallMediaPhase.connected &&
              h.rooms.length == rooms,
        );
      }
      expect(h.log.where((line) => line.startsWith('connect')), hasLength(3));
    });

    test('a lost connection is tried again by itself while the SFU cannot be '
        'reached, saying so, and at once when asked', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.controller.setMicrophoneEnabled(false);
      await h.controller.setCameraEnabled(true);
      await h.connected();

      h.failConnect = true;
      h.room_.end(CallMediaRoomEnd.lost);
      final waiting = await h.until(
        (state) => state.failure == CallMediaFailure.sfuUnreachable,
      );
      expect(waiting.phase, CallMediaPhase.reconnecting);
      expect(waiting.local.microphoneWanted, isFalse);
      expect(waiting.local.cameraWanted, isTrue);
      expect(h.rooms[1].disposed, isTrue);

      await h.until((_) => h.rooms.length == 4);
      expect(h.state.phase, CallMediaPhase.reconnecting);
      expect(h.state.failure, CallMediaFailure.sfuUnreachable);

      h.failConnect = false;
      final rooms = h.rooms.length;
      await h.controller.retry();
      expect(h.rooms, hasLength(rooms + 1));
      expect(h.state.phase, CallMediaPhase.connected);
      expect(h.state.failure, isNull);
      expect(h.state.local.microphoneOn, isFalse);
      expect(h.state.local.cameraOn, isTrue);
      expect(h.log.where((line) => line.startsWith('release')), isEmpty);
    });

    test('a token the server cannot hand out yet is asked for again while '
        'reconnecting', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      h.link.tokenError = const HubException('down', code: HubErrorCode.server);
      h.room_.end(CallMediaRoomEnd.lost);
      await h.until(
        (state) => state.failure == CallMediaFailure.sfuUnreachable,
      );
      expect(h.rooms, hasLength(1));

      h.link.tokenError = null;
      await h.until((state) => state.phase == CallMediaPhase.connected);
      expect(h.rooms, hasLength(2));
    });

    test(
      'a token refused for good while reconnecting fails the media',
      () async {
        final h = Harness(initial: session());
        await h.controller.start();
        await h.connected();

        h.link.tokenError = const HubException(
          'no',
          code: HubErrorCode.forbidden,
        );
        h.room_.end(CallMediaRoomEnd.lost);
        final state = await h.until(
          (state) => state.phase == CallMediaPhase.failed,
        );

        expect(state.failure, CallMediaFailure.session);
        expect(h.log.last, 'release guard1');
      },
    );

    test('leaving while waiting to reconnect connects no more', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();
      h.failConnect = true;
      h.room_.end(CallMediaRoomEnd.lost);
      await h.until(
        (state) => state.failure == CallMediaFailure.sfuUnreachable,
      );
      final rooms = h.rooms.length;

      final leaving = h.controller.leave();
      h.link.tell(session(own: OwnCallState.idle));
      await leaving;
      await Future<void>.delayed(Harness.shortReconnectDelay * 5);

      expect(h.rooms, hasLength(rooms));
      expect(h.state.phase, CallMediaPhase.idle);
      expect(h.state.failure, isNull);
      expect(h.log.last, 'release guard1');
    });

    for (final waitingFor in ['a token', 'the SFU']) {
      test('what the user turns off while the connection is made again is '
          'never sent, waiting for $waitingFor', () async {
        final h = Harness(initial: session());
        await h.controller.start();
        await h.controller.setCameraEnabled(true);
        await h.connected();
        final byToken = waitingFor == 'a token';
        if (byToken) {
          h.link.tokenGate = Completer();
        } else {
          h.gateConnect = true;
        }

        h.room_.end(CallMediaRoomEnd.lost);
        await h.until((state) => state.phase == CallMediaPhase.reconnecting);
        if (!byToken) {
          await h.logged('connect ws://sfu.test jwt2');
        }
        await pumpEventQueue();
        final muting = h.controller.setMicrophoneEnabled(false);
        final hiding = h.controller.setCameraEnabled(false);
        expect(h.state.local.microphoneWanted, isFalse);
        expect(h.state.local.cameraWanted, isFalse);
        if (byToken) {
          h.link.tokenGate!.complete();
        } else {
          h.room_.connectGate!.complete();
        }
        await (muting, hiding).wait;
        final state = await h.connected();

        final again = h.log.skipWhile(
          (line) => line != 'connect ws://sfu.test jwt2',
        );
        expect(again, isNot(contains('microphone true')));
        expect(again, isNot(contains('camera true')));
        expect(state.local.microphoneOn, isFalse);
        expect(state.local.cameraOn, isFalse);
      });
    }

    test('a microphone turned off while it is being turned on is off by the '
        'time the call says it is connected', () async {
      final h = Harness(initial: session());
      h.gateMicrophone = true;
      await h.controller.start();
      await h.logged('connect ws://sfu.test jwt1');
      await pumpEventQueue();

      final muting = h.controller.setMicrophoneEnabled(false);
      h.room_.microphoneGate!.complete();
      final state = await h.connected();
      await muting;

      expect(state.local.microphoneOn, isFalse);
      expect(h.log.where((line) => line.startsWith('microphone')).take(2), [
        'microphone true',
        'microphone false',
      ]);
    });

    test('a retry asked for before leaving connects nothing once the call is '
        'being left', () async {
      final h = Harness(
        initial: session(),
        reconnectDelay: const Duration(hours: 1),
      );
      await h.controller.start();
      await h.connected();
      h.failConnect = true;
      h.room_.end(CallMediaRoomEnd.lost);
      await h.until(
        (state) => state.failure == CallMediaFailure.sfuUnreachable,
      );
      final rooms = h.rooms.length;
      final tokens = h.link.tokens;
      bool captured(String line) =>
          line.startsWith('microphone') || line.startsWith('camera');
      final captures = h.log.where(captured).length;

      // A device change holds the queue, so the retry waits behind it.
      h.catalog.listGate = Completer();
      h.catalog.replace([mic1]);
      final retrying = h.controller.retry();
      h.link.leaveGate = Completer();
      final leaving = h.controller.leave();
      h.failConnect = false;
      h.catalog.listGate!.complete();
      await retrying;

      expect(h.rooms, hasLength(rooms));
      expect(h.link.tokens, tokens);
      expect(h.log.where(captured), hasLength(captures));

      h.link.leaveGate!.complete();
      h.link.tell(session(own: OwnCallState.idle));
      await leaving;
      expect(h.rooms, hasLength(rooms));
      expect(h.state.phase, CallMediaPhase.idle);
    });

    test('a token the SFU refuses while reconnecting fails the media, giving '
        'the lease back once', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      h.sfuError = const CallSfuRefused('401');
      h.room_.end(CallMediaRoomEnd.lost);
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );
      await Future<void>.delayed(Harness.shortReconnectDelay * 5);

      expect(state.failure, CallMediaFailure.session);
      expect(h.rooms, hasLength(2));
      expect(h.log.where((line) => line.startsWith('release')), [
        'release guard1',
      ]);
    });

    test('a connection that never got through is not tried again until '
        'asked', () async {
      final h = Harness(initial: session());
      h.failConnect = true;
      await h.controller.start();
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );
      expect(state.failure, CallMediaFailure.sfuUnreachable);
      await Future<void>.delayed(Harness.shortReconnectDelay * 5);
      expect(h.rooms, hasLength(1));
      expect(h.log.last, 'release guard1');

      h.failConnect = false;
      await h.controller.retry();
      await h.connected();
      expect(h.rooms, hasLength(2));
    });

    test('a place on the SFU someone else took is not taken back by '
        'itself', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      h.room_.end(CallMediaRoomEnd.replaced);
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );
      expect(state.failure, CallMediaFailure.replaced);
      expect(h.rooms, hasLength(1));

      await h.controller.retry();
      await h.connected();
      expect(h.rooms, hasLength(2));
    });

    test('without a sound server the call has no media and says why', () async {
      final h = Harness(initial: session(), noAudio: true);
      await h.controller.start();
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );

      expect(state.failure, CallMediaFailure.noAudioService);
      expect(h.rooms, isEmpty);
    });

    test('without a token the lease goes back', () async {
      final h = Harness(initial: session());
      h.link.tokenError = const HubException('no', code: HubErrorCode.network);
      await h.controller.start();
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );

      expect(state.failure, CallMediaFailure.session);
      expect(h.log, ['lease', 'release guard1']);
    });

    test('keys that cannot be had end the media', () async {
      final h = Harness(initial: session());
      h.link.keysError = const HubException('no', code: HubErrorCode.unknown);
      await h.controller.start();
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );

      expect(state.failure, CallMediaFailure.session);
      expect(h.room_.disposed, isTrue);
      expect(h.log.last, 'release guard1');
      expect(h.link.keyEvents.hasListener, isFalse);
    });

    test('an SFU that cannot be reached fails the media', () async {
      final h = Harness(initial: session())..failConnect = true;
      await h.controller.start();
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );

      expect(state.failure, CallMediaFailure.sfuUnreachable);
      expect(h.rooms.single.disposed, isTrue);
      expect(h.log.last, 'release guard1');
    });
  });

  group('capture', () {
    test('a camera that cannot capture leaves the call connected', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();
      h.room_.cameraFails = true;

      await h.controller.setCameraEnabled(true);

      expect(h.state.local.cameraFailed, isTrue);
      expect(h.state.local.cameraOn, isFalse);
      expect(h.state.phase, CallMediaPhase.connected);
    });

    test('muting and unmuting reach the room and the state', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();

      await h.controller.setMicrophoneEnabled(false);
      expect(h.state.local.microphoneOn, isFalse);
      await h.controller.setMicrophoneEnabled(true);
      expect(h.state.local.microphoneOn, isTrue);
      expect(h.log.where((line) => line.startsWith('microphone')), [
        'microphone true',
        'microphone false',
        'microphone true',
      ]);
    });

    test('what is asked before connecting is what gets sent', () async {
      final h = Harness();
      await h.controller.start();
      await h.controller.setMicrophoneEnabled(false);
      await h.controller.setCameraEnabled(true);
      expect(h.rooms, isEmpty);

      h.link.tell(session());
      await h.connected();

      expect(h.log, containsAllInOrder(['microphone false', 'camera true']));
    });
  });

  group('cameras of the portal', () {
    test('the camera is captured once the user allows the cameras, which are '
        'listed from then on, and the call goes on meanwhile', () async {
      final portal = FakeCameraPortal();
      final h = Harness(initial: session(), cameraPortal: portal);
      await h.controller.start();
      await h.connected();

      await h.controller.setCameraEnabled(true);
      await h.controller.setMicrophoneEnabled(false);
      expect(portal.asked, hasLength(1));
      expect(h.log, isNot(contains('camera true')));
      expect(h.log.last, 'microphone false');

      h.catalog.devices = [cam1];
      portal.asked.single.answer.complete(CameraAccess.allowed);
      await h.until((state) => state.local.cameraOn);

      expect(h.state.devices.videoInputs, [cam1]);
      expect(h.state.local.cameraFailed, isFalse);
    });

    test(
      'turning the camera on again asks the portal again, so that a '
      'PipeWire connection lost meanwhile is made anew before capturing',
      () async {
        final portal = FakeCameraPortal();
        final h = Harness(initial: session(), cameraPortal: portal);
        await h.controller.start();
        await h.connected();
        await h.controller.setCameraEnabled(true);
        portal.asked.single.answer.complete(CameraAccess.allowed);
        await h.until((state) => state.local.cameraOn);
        await h.controller.setCameraEnabled(false);
        h.log.clear();

        await h.controller.setCameraEnabled(true);
        expect(portal.asked, hasLength(2));
        expect(h.log, isNot(contains('camera true')));
        portal.asked.last.answer.complete(CameraAccess.allowed);
        await h.until((state) => state.local.cameraOn);
        expect(h.log, contains('camera true'));

        await h.controller.leave();
        await h.controller.join(CallIntent.video, camera: true);
        expect(portal.asked, hasLength(3));
      },
    );

    test('cameras the user does not allow, or that fail, fail the camera '
        'without capturing', () async {
      for (final access in [CameraAccess.denied, CameraAccess.failed]) {
        final portal = FakeCameraPortal();
        final h = Harness(initial: session(), cameraPortal: portal);
        await h.controller.start();
        await h.connected();

        await h.controller.setCameraEnabled(true);
        portal.asked.single.answer.complete(access);
        await h.until((state) => state.local.cameraFailed);

        expect(h.log, isNot(contains('camera true')));
        expect(h.state.local.cameraOn, isFalse);
        expect(h.state.phase, CallMediaPhase.connected);
      }
    });

    test('a video call asks when joining, and captures once connected and '
        'allowed', () async {
      final portal = FakeCameraPortal();
      final h = Harness(cameraPortal: portal);
      await h.controller.start();

      await h.controller.join(CallIntent.video, camera: true);
      expect(portal.asked, hasLength(1));
      h.link.tell(session());
      await h.connected();
      expect(h.log, isNot(contains('camera true')));

      portal.asked.single.answer.complete(CameraAccess.allowed);
      await h.until((state) => state.local.cameraOn);
    });

    test('a voice call never asks', () async {
      final portal = FakeCameraPortal();
      final h = Harness(cameraPortal: portal);
      await h.controller.start();

      await h.controller.join(CallIntent.audio);
      h.link.tell(session());
      await h.connected();

      expect(portal.asked, isEmpty);
    });

    test('turning the camera off, leaving or closing while the user is '
        'asked stops waiting for the answer', () async {
      final portal = FakeCameraPortal();
      final h = Harness(initial: session(), cameraPortal: portal);
      await h.controller.start();
      await h.connected();

      await h.controller.setCameraEnabled(true);
      await h.controller.setCameraEnabled(false);
      expect(portal.asked.single.cancelled, isTrue);
      portal.asked.single.answer.complete(CameraAccess.allowed);
      await pumpEventQueue();
      expect(h.log, isNot(contains('camera true')));

      await h.controller.setCameraEnabled(true);
      expect(portal.asked, hasLength(2));
      await h.controller.leave();
      expect(portal.asked.last.cancelled, isTrue);

      await h.controller.join(CallIntent.video, camera: true);
      expect(portal.asked, hasLength(3));
      await h.controller.dispose();
      expect(portal.asked.last.cancelled, isTrue);
    });
  });

  group('giving up', () {
    test('leaving while the SFU is being joined captures nothing, and '
        'leaves the SFU once the membership is gone', () async {
      final h = Harness(initial: session());
      h.gateConnect = true;
      await h.controller.start();
      await pumpEventQueue();
      expect(h.rooms, hasLength(1));

      h.link.leaveGate = Completer();
      final leaving = h.controller.leave();
      await pumpEventQueue();
      h.room_.connectGate!.complete();
      await pumpEventQueue();
      expect(h.room_.disposed, isFalse);
      h.link.leaveGate!.complete();
      await leaving;

      expect(h.log, isNot(contains('microphone true')));
      expect(h.log, isNot(contains('mediaConnected')));
      expect(h.log.skipWhile((line) => line != 'leave'), [
        'leave',
        'left',
        'dispose',
        'release guard1',
      ]);
      expect(h.state.phase, CallMediaPhase.idle);
      expect(h.state.failure, isNull);
    });

    test('leaving while the microphone is captured captures nothing more, '
        'and leaves the SFU once the membership is gone', () async {
      final h = Harness(initial: session())..link.known = [key(0)];
      h.gateMicrophone = true;
      await h.controller.start();
      await pumpEventQueue();
      h.link.leaveGate = Completer();

      final leaving = h.controller.leave();
      await pumpEventQueue();
      h.room_.microphoneGate!.complete();
      await pumpEventQueue();
      expect(h.room_.disposed, isFalse);
      h.link.leaveGate!.complete();
      await leaving;

      expect(h.log, isNot(contains('camera false')));
      expect(h.log, isNot(contains('mediaConnected')));
      expect(h.log.skipWhile((line) => line != 'left'), [
        'left',
        'dispose',
        'release guard1',
      ]);
      expect(h.state.phase, CallMediaPhase.idle);
    });

    test('a call that ends while the token comes makes no room', () async {
      final h = Harness(initial: session());
      h.link.tokenGate = Completer();
      await h.controller.start();
      await h.until((state) => state.phase == CallMediaPhase.connecting);

      h.link.tell(session(own: OwnCallState.ended));
      h.link.tokenGate!.complete();
      await h.until((_) => h.log.lastOrNull == 'release guard1');

      expect(h.rooms, isEmpty);
      expect(h.state.phase, CallMediaPhase.idle);
    });

    test(
      'disposing while the microphone is captured captures nothing more',
      () async {
        final h = Harness(initial: session())..link.known = [key(0)];
        h.gateMicrophone = true;
        await h.controller.start();
        await pumpEventQueue();
        expect(h.log, contains('key own:$ownIdentity 0'));

        final disposing = h.controller.dispose();
        await pumpEventQueue();
        expect(h.room_.disposed, isTrue);
        h.room_.microphoneGate!.complete();
        await disposing;

        expect(h.log, isNot(contains('camera false')));
        expect(h.log, isNot(contains('mediaConnected')));
        expect(h.log.last, 'release guard1');
      },
    );

    test('media sent unencrypted stops at once when the call comes to be '
        'encrypted, and goes on encrypted', () async {
      final h = Harness(initial: session(encrypted: false))
        ..link.known = [key(0)];
      await h.controller.start();
      await h.connected();
      final unencrypted = h.room_;
      final told = <(bool?, bool)>[];
      h.controller.state.addListener(
        () => told.add((h.state.encrypted, unencrypted.disposed)),
      );

      // Something else holding the queue does not hold up the stop.
      unencrypted.microphoneGate = Completer();
      final muting = h.controller.setMicrophoneEnabled(false);
      h.link.tell(session());
      await pumpEventQueue();
      expect(unencrypted.disposed, isTrue);
      unencrypted.microphoneGate!.complete();
      await muting;
      await h.until(
        (state) =>
            h.rooms.length == 2 && state.phase == CallMediaPhase.connected,
      );

      expect(h.room_.encrypted, isTrue);
      expect(
        h.log.skipWhile((line) => line != 'dispose'),
        containsAllInOrder([
          'dispose',
          'room encrypted=true',
          'key own:$ownIdentity 0',
          'microphone false',
        ]),
      );
      expect(told.where((told) => told.$1 == true && !told.$2), isEmpty);
      expect(h.state.encrypted, isTrue);
    });

    test('a call that comes to be encrypted while connecting connects '
        'encrypted', () async {
      final h = Harness(initial: session(encrypted: false));
      h.gateConnect = true;
      await h.controller.start();
      await pumpEventQueue();
      expect(h.rooms, hasLength(1));

      h.link.tell(session());
      await pumpEventQueue();
      expect(h.rooms.single.disposed, isTrue);
      h.rooms.single.connectGate!.complete();
      h.gateConnect = false;
      await h.until(
        (state) =>
            h.rooms.length == 2 && state.phase == CallMediaPhase.connected,
      );

      expect(h.log.where((line) => line == 'mediaConnected'), hasLength(1));
      expect(h.rooms.first.encrypted, isFalse);
      expect(h.rooms.last.encrypted, isTrue);
      expect(h.state.failure, isNull);
    });

    test('a key that cannot be put in later fails the media', () async {
      final h = Harness(initial: session());
      await h.controller.start();
      await h.connected();
      h.room_.refusedKeyIndex = 7;

      h.link.keyEvents.add(key(7, identity: hashed));
      final state = await h.until(
        (state) => state.phase == CallMediaPhase.failed,
      );

      expect(state.failure, CallMediaFailure.media);
      expect(h.room_.disposed, isTrue);
    });
  });

  group('devices', () {
    test('devices are listed under the lease and chosen ones go to the '
        'room', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1, mic2, cam1, cam2, out1];
      await h.controller.start();
      final state = await h.connected();

      expect(state.devices.audioInputs, [mic1, mic2]);
      expect(state.devices.videoInputs, [cam1, cam2]);
      expect(state.devices.audioOutputs, [out1]);

      await h.controller.useDevice(cam2);
      await h.controller.useDevice(mic2);

      expect(
        h.log,
        containsAllInOrder(['use videoinput cam2', 'use audioinput mic2']),
      );
      expect(h.state.devices.chosen, {
        CallDeviceKind.videoInput: cam2,
        CallDeviceKind.audioInput: mic2,
      });
    });

    test('a device the platform does not let calls choose is left to the '
        'system', () async {
      final h = Harness(
        initial: session(),
        choice: const CallDeviceChoice(audioInput: false, audioOutput: true),
      );
      h.catalog.devices = [mic1, mic2];
      await h.controller.start();
      await h.connected();

      await h.controller.useDevice(mic2);

      expect(h.log, isNot(contains('use audioinput mic2')));
      expect(h.state.devices.chosen, isEmpty);
    });

    test('devices chosen before go to the next connection', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [cam1, cam2];
      await h.controller.start();
      await h.connected();
      await h.controller.useDevice(cam2);

      h.room_.end(CallMediaRoomEnd.lost);
      await h.until((_) => h.rooms.length == 2);

      expect(h.rooms.last.devices, [cam2]);
    });

    test('a chosen device that is unplugged gives way to the first one '
        'left', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1, mic2];
      await h.controller.start();
      await h.connected();
      await h.controller.useDevice(mic2);

      h.catalog.replace([mic1]);
      final state = await h.until(
        (state) => state.devices.audioInputs.length == 1,
      );

      expect(h.log.last, 'use audioinput mic1');
      expect(state.devices.chosen, {CallDeviceKind.audioInput: mic1});
    });

    test('a device standing in that is unplugged too gives way the same, '
        'and the chosen one takes over again once it is back', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1, mic2, mic3];
      await h.controller.start();
      await h.connected();
      await h.controller.useDevice(mic2);
      Iterable<String> uses() =>
          h.log.where((line) => line.startsWith('use audioinput'));

      h.catalog.replace([mic1, mic3]);
      await h.until((state) => state.devices.audioInputs.length == 2);
      h.catalog.replace([mic3]);
      var state = await h.until(
        (state) => state.devices.audioInputs.length == 1,
      );
      expect(uses(), [
        'use audioinput mic2',
        'use audioinput mic1',
        'use audioinput mic3',
      ]);
      expect(state.devices.chosen, {CallDeviceKind.audioInput: mic3});

      h.catalog.replace([mic2, mic3]);
      state = await h.until((state) => state.devices.audioInputs.length == 2);
      expect(uses().last, 'use audioinput mic2');
      expect(state.devices.chosen, {CallDeviceKind.audioInput: mic2});
    });

    test('a device standing in stays while others come and go', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1, mic2];
      await h.controller.start();
      await h.connected();
      await h.controller.useDevice(mic2);
      h.catalog.replace([mic1]);
      await h.until((state) => state.devices.audioInputs.length == 1);

      h.catalog.replace([mic3, mic1]);
      final state = await h.until(
        (state) => state.devices.audioInputs.length == 2,
      );

      expect(h.log.last, 'use audioinput mic1');
      expect(state.devices.chosen, {CallDeviceKind.audioInput: mic1});
    });

    test('once every device of a chosen kind is gone, the first one plugged '
        'in is used', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1, mic2];
      await h.controller.start();
      await h.connected();
      await h.controller.useDevice(mic2);

      h.catalog.replace([]);
      var state = await h.until((state) => state.devices.audioInputs.isEmpty);
      expect(state.devices.chosen, isEmpty);

      h.catalog.replace([mic3]);
      state = await h.until((state) => state.devices.audioInputs.isNotEmpty);
      expect(h.log.last, 'use audioinput mic3');
      expect(state.devices.chosen, {CallDeviceKind.audioInput: mic3});
    });

    test('a device plugged in shows up', () async {
      final h = Harness(initial: session());
      h.catalog.devices = [mic1];
      await h.controller.start();
      await h.connected();

      h.catalog.replace([mic1, mic2]);
      final state = await h.until(
        (state) => state.devices.audioInputs.length == 2,
      );

      expect(state.devices.audioInputs, [mic1, mic2]);
      expect(h.log.where((line) => line.startsWith('use')), isEmpty);
    });
  });
}
