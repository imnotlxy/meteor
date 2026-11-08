import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' show BaseKeyProvider;
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_frame_encryption.dart';

class FakeKeyProvider implements rtc.KeyProvider {
  FakeKeyProvider(this.log);

  final List<String> log;

  @override
  Future<bool> setKey({
    required String participantId,
    required int index,
    required Uint8List key,
  }) async {
    log.add('key ${utf8.decode(key)} of $participantId at $index');
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeTrack implements rtc.MediaStreamTrack {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A received track, which plays while enabled, as a native track does
/// from the moment it is brought on.
class FakeRemoteTrack implements rtc.MediaStreamTrack {
  FakeRemoteTrack(this.log, this.id);

  final List<String> log;

  @override
  final String id;

  var _enabled = true;

  @override
  bool get enabled => _enabled;

  @override
  set enabled(bool enabled) {
    log.add('track $id enabled $enabled');
    _enabled = enabled;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeReceiver implements rtc.RTCRtpReceiver {
  FakeReceiver(this.receiverId, this.track);

  @override
  final String receiverId;

  @override
  final rtc.MediaStreamTrack track;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeStream implements rtc.MediaStream {
  FakeStream(this.id);

  @override
  final String id;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeSender implements rtc.RTCRtpSender {
  FakeSender(this.senderId);

  @override
  final String senderId;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeTransceiver implements rtc.RTCRtpTransceiver {
  FakeTransceiver(this.sender);

  @override
  final rtc.RTCRtpSender sender;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A peer connection that records what is done to it; a sender it hands
/// out would send from the moment a negotiation takes it in.
class FakePeerConnection implements rtc.RTCPeerConnection {
  FakePeerConnection(this.log);

  final List<String> log;
  var senders_ = 0;
  final remote = <rtc.RTCRtpReceiver>[];

  /// Where the native layer brings remote tracks on.
  @override
  Function(rtc.RTCTrackEvent event)? onTrack;

  @override
  Future<List<rtc.RTCRtpReceiver>> getReceivers() async => remote;

  @override
  Future<void> setLocalDescription(
    rtc.RTCSessionDescription description,
  ) async => log.add('setLocalDescription ${description.type}');

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    final sender = FakeSender('s${++senders_}');
    log.add('addTransceiver ${sender.senderId}');
    return FakeTransceiver(sender);
  }

  @override
  Future<bool> removeTrack(rtc.RTCRtpSender sender) async {
    log.add('removeTrack ${sender.senderId}');
    return true;
  }

  @override
  Future<void> close() async => log.add('close');

  @override
  Future<void> dispose() async => log.add('dispose');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeCryptor implements rtc.FrameCryptor {
  FakeCryptor(this.log, this.name, this.participantId);

  final List<String> log;
  final String name;

  @override
  final String participantId;

  @override
  Function(String participantId, rtc.FrameCryptorState state)?
  onFrameCryptorStateChanged;

  @override
  Future<bool> setEnabled(bool enabled) async {
    log.add('$name enabled $enabled');
    return true;
  }

  @override
  Future<bool> setKeyIndex(int index) async {
    log.add('$name keyIndex $index');
    return true;
  }

  @override
  Future<void> dispose() async => log.add('$name dispose');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeCryptors implements rtc.FrameCryptorFactory {
  FakeCryptors(this.log);

  final List<String> log;

  @override
  Future<rtc.FrameCryptor> createFrameCryptorForRtpSender({
    required String participantId,
    required rtc.RTCRtpSender sender,
    required rtc.Algorithm algorithm,
    required rtc.KeyProvider keyProvider,
  }) async {
    log.add('cryptor ${sender.senderId} of $participantId');
    return FakeCryptor(log, sender.senderId, participantId);
  }

  @override
  Future<rtc.FrameCryptor> createFrameCryptorForRtpReceiver({
    required String participantId,
    required rtc.RTCRtpReceiver receiver,
    required rtc.Algorithm algorithm,
    required rtc.KeyProvider keyProvider,
  }) async {
    final name = 'r${++receiving_}';
    log.add('cryptor $name for ${receiver.receiverId} of $participantId');
    await hold?.future;
    return receiving[name] = FakeCryptor(log, name, participantId);
  }

  var receiving_ = 0;

  /// The receivers' cryptors, in the order they were made: r1, r2, …
  final receiving = <String, FakeCryptor>{};

  /// Holds back the receivers' cryptors while set.
  Completer<void>? hold;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Harness {
  Harness() {
    encryption = CallFrameEncryption(
      BaseKeyProvider(
        FakeKeyProvider(log),
        rtc.KeyProviderOptions(
          sharedKey: false,
          ratchetSalt: Uint8List(0),
          ratchetWindowSize: 0,
        ),
      ),
      cryptors: cryptors,
      peerConnections: (configuration, [constraints = const {}]) async =>
          made = FakePeerConnection(log),
    );
  }

  final log = <String>[];
  late final CallFrameEncryption encryption;
  FakePeerConnection? made;

  Future<rtc.RTCPeerConnection> connection() =>
      encryption.createPeerConnection(const {});

  FakeCryptors get cryptors => _cryptors;
  late final _cryptors = FakeCryptors(log);

  /// What livekit_client was handed of the tracks brought on.
  final handed = <rtc.MediaStreamTrack>[];

  /// Has the native layer bring on track [id] of [participantSid] with
  /// receiver [receiverId], on [pc] as livekit_client listens to it.
  FakeRemoteTrack bringOn(
    rtc.RTCPeerConnection pc,
    String id, {
    String participantSid = 'PA_them',
    String? receiverId,
    bool withStream = true,
  }) {
    pc.onTrack = (event) => handed.add(event.track);
    final track = FakeRemoteTrack(log, id);
    final receiver = FakeReceiver(receiverId ?? 'rx_$id', track);
    made!.remote.add(receiver);
    made!.onTrack!(
      rtc.RTCTrackEvent(
        receiver: receiver,
        streams: [if (withStream) FakeStream('$participantSid|TR_$id')],
        track: track,
      ),
    );
    return track;
  }

  void report(String cryptor, rtc.FrameCryptorState state) {
    final made = cryptors.receiving[cryptor]!;
    made.onFrameCryptorStateChanged!(made.participantId, state);
  }

  Future<void> answer(rtc.RTCPeerConnection pc) =>
      pc.setLocalDescription(rtc.RTCSessionDescription('', 'answer'));
}

Future<rtc.RTCRtpTransceiver> addTrack(rtc.RTCPeerConnection pc) =>
    pc.addTransceiver(
      track: FakeTrack(),
      kind: rtc.RTCRtpMediaType.RTCRtpMediaTypeAudio,
      init: rtc.RTCRtpTransceiverInit(),
    );

void main() {
  test('a track is handed out only once its sender encrypts under the own '
      'key', () async {
    final h = Harness();
    final pc = await h.connection();
    var added = false;

    final adding = addTrack(pc).then((transceiver) {
      h.log.add('added ${transceiver.sender.senderId}');
      added = true;
    });
    await pumpEventQueue();
    expect(added, isFalse);
    expect(h.log, ['addTransceiver s1']);

    await h.encryption.useOwnKey('me', 3);
    await adding;

    expect(h.log, [
      'addTransceiver s1',
      'cryptor s1 of me',
      's1 keyIndex 3',
      's1 enabled true',
      'added s1',
    ]);
  });

  test('a track added once the own key is in is encrypted under its latest '
      'index, as are those added before', () async {
    final h = Harness();
    final pc = await h.connection();
    await h.encryption.useOwnKey('me', 3);
    await addTrack(pc);

    await h.encryption.useOwnKey('me', 4);
    await addTrack(pc);

    expect(
      h.log,
      containsAllInOrder([
        's1 keyIndex 4',
        'addTransceiver s2',
        'cryptor s2 of me',
        's2 keyIndex 4',
        's2 enabled true',
      ]),
    );
  });

  test('a track still waiting for the own key when the room goes is taken '
      'off its sender', () async {
    final h = Harness();
    final pc = await h.connection();

    final adding = addTrack(pc);
    await pumpEventQueue();
    h.encryption.abandon();

    await expectLater(adding, throwsA(isA<CallFrameEncryptionClosed>()));
    expect(h.log, ['addTransceiver s1', 'removeTrack s1']);
  });

  test('the cryptors of a connection go only once it is closed', () async {
    final h = Harness();
    final pc = await h.connection();
    await h.encryption.useOwnKey('me', 0);
    await addTrack(pc);
    h.log.clear();

    h.encryption.abandon();
    expect(h.log, isEmpty);
    await pc.close();
    await h.encryption.close();

    expect(h.log, ['close', 's1 dispose']);
  });

  test('a sender taken off loses its cryptor', () async {
    final h = Harness();
    final pc = await h.connection();
    await h.encryption.useOwnKey('me', 0);
    final transceiver = await addTrack(pc);
    h.log.clear();

    await pc.removeTrack(transceiver.sender);
    await h.encryption.useOwnKey('me', 1);

    expect(h.log, ['removeTrack s1', 's1 dispose']);
  });

  group('received media', () {
    const ok = rtc.FrameCryptorState.FrameCryptorStateOk;
    const missingKey = rtc.FrameCryptorState.FrameCryptorStateMissingKey;
    const failed = rtc.FrameCryptorState.FrameCryptorStateDecryptionFailed;

    test('a remote track is muted as it is brought on, and livekit_client '
        'enabling it lets it play only once a frame of it decrypts', () async {
      final h = Harness();
      final pc = await h.connection();

      h.bringOn(pc, 'a');
      expect(h.log.first, 'track a enabled false');
      // RemoteTrack.start() as livekit_client subscribes.
      h.handed.single.enabled = true;
      await h.answer(pc);

      expect(h.log, [
        'track a enabled false',
        'cryptor r1 for rx_a of PA_them',
        'r1 enabled true',
        'r1 keyIndex 0',
        'setLocalDescription answer',
      ]);
      expect(h.handed.single.enabled, isTrue);

      h.log.clear();
      h.report('r1', ok);
      expect(h.log, ['track a enabled true']);
    });

    test('an answer goes out only once the cryptors of the tracks it lets '
        'the SFU send are enabled, and with every other track muted', () async {
      final h = Harness();
      final pc = await h.connection();
      h.cryptors.hold = Completer();
      h.bringOn(pc, 'a');
      final untold = FakeRemoteTrack(h.log, 'b');
      h.made!.remote.add(FakeReceiver('rx_b', untold));

      var answered = false;
      final answering = h.answer(pc).then((_) => answered = true);
      await pumpEventQueue();
      expect(answered, isFalse);

      h.cryptors.hold!.complete();
      await answering;
      expect(h.log, [
        'track a enabled false',
        'cryptor r1 for rx_a of PA_them',
        'r1 enabled true',
        'r1 keyIndex 0',
        'track b enabled false',
        'setLocalDescription answer',
      ]);
    });

    test('a track that fails to decrypt from the first frame never plays, '
        'and makes its publisher undecryptable', () async {
      final h = Harness();
      var changes = 0;
      h.encryption.onDecryptionChanged = () => changes++;
      h.encryption.learnParticipant('PA_them', 'them');
      final pc = await h.connection();
      final track = h.bringOn(pc, 'a');
      h.handed.single.enabled = true;
      await h.answer(pc);

      h.report('r1', missingKey);

      expect(track.enabled, isFalse);
      expect(h.log, isNot(contains('track a enabled true')));
      expect(h.encryption.undecryptable('them'), isTrue);
      expect(changes, 1);
    });

    test('a track plays only while its cryptor last decrypted a frame and '
        'livekit_client wants it', () async {
      final h = Harness();
      h.encryption.learnParticipant('PA_them', 'them');
      final pc = await h.connection();
      final track = h.bringOn(pc, 'a');
      final handed = h.handed.single..enabled = true;
      await h.answer(pc);

      h.report('r1', ok);
      expect(track.enabled, isTrue);
      h.report('r1', failed);
      expect(track.enabled, isFalse);
      expect(h.encryption.undecryptable('them'), isTrue);
      h.report('r1', ok);
      expect(track.enabled, isTrue);
      expect(h.encryption.undecryptable('them'), isFalse);

      handed.enabled = false;
      expect(track.enabled, isFalse);
      h.report('r1', ok);
      expect(track.enabled, isFalse);
      handed.enabled = true;
      expect(track.enabled, isTrue);
    });

    test('a receiver brought on again starts a reception of its own, muted '
        'until its new cryptor decrypts, whatever the last one did', () async {
      final h = Harness();
      final pc = await h.connection();
      h.bringOn(pc, 'a');
      h.handed.last.enabled = true;
      await h.answer(pc);
      h.report('r1', ok);
      h.log.clear();

      final again = h.bringOn(pc, 'a2', receiverId: 'rx_a');
      h.handed.last.enabled = true;
      await h.answer(pc);

      expect(h.log, [
        'track a enabled false',
        'r1 dispose',
        'track a2 enabled false',
        'cryptor r2 for rx_a of PA_them',
        'r2 enabled true',
        'r2 keyIndex 0',
        'setLocalDescription answer',
      ]);
      h.report('r1', ok);
      expect(again.enabled, isFalse);
      h.report('r2', ok);
      expect(again.enabled, isTrue);
    });

    test('a track livekit_client lets go of stays muted, whatever its '
        'cryptor says late', () async {
      final h = Harness();
      var changes = 0;
      h.encryption.onDecryptionChanged = () => changes++;
      h.encryption.learnParticipant('PA_them', 'them');
      final pc = await h.connection();
      final track = h.bringOn(pc, 'a');
      final handed = h.handed.single..enabled = true;
      await h.answer(pc);
      h.report('r1', failed);

      await h.encryption.letGo(handed);
      expect(h.log, containsAllInOrder(['r1 dispose']));
      expect(h.encryption.undecryptable('them'), isFalse);
      expect(changes, 2);
      h.report('r1', ok);
      handed.enabled = true;
      expect(track.enabled, isFalse);
      await h.answer(pc);
      expect(track.enabled, isFalse);
    });

    test('a cryptor that comes after its track was let go of is disposed '
        'unused', () async {
      final h = Harness();
      final pc = await h.connection();
      h.cryptors.hold = Completer();
      final track = h.bringOn(pc, 'a');
      await h.encryption.letGo(h.handed.single);
      h.cryptors.hold!.complete();
      await h.answer(pc);

      expect(h.log, [
        'track a enabled false',
        'cryptor r1 for rx_a of PA_them',
        'r1 dispose',
        'track a enabled false',
        'setLocalDescription answer',
      ]);
      expect(track.enabled, isFalse);
    });

    test('a participant is undecryptable while any of its tracks is', () async {
      final h = Harness();
      h.encryption
        ..learnParticipant('PA_them', 'them')
        ..learnParticipant('PA_other', 'other');
      final pc = await h.connection();
      h.bringOn(pc, 'audio');
      h.bringOn(pc, 'video');
      h.bringOn(pc, 'x', participantSid: 'PA_other');
      await h.answer(pc);

      h.report('r1', ok);
      h.report('r2', failed);
      h.report('r3', ok);
      expect(h.encryption.undecryptable('them'), isTrue);
      expect(h.encryption.undecryptable('other'), isFalse);

      h.report('r1', ok);
      expect(h.encryption.undecryptable('them'), isTrue);
      h.report('r2', ok);
      expect(h.encryption.undecryptable('them'), isFalse);
    });

    test('a participant whose track failed before it was known is '
        'undecryptable once it is', () async {
      final h = Harness();
      var changes = 0;
      h.encryption.onDecryptionChanged = () => changes++;
      final pc = await h.connection();
      h.bringOn(pc, 'a');
      await h.answer(pc);
      h.report('r1', missingKey);
      expect(h.encryption.undecryptable('them'), isFalse);

      h.encryption.learnParticipant('PA_them', 'them');
      expect(h.encryption.undecryptable('them'), isTrue);
      expect(changes, 2);
    });

    test('the keys of an identity are decrypted under each participant sid '
        'of it, whichever is known first', () async {
      final h = Harness();
      CallMediaKey key(int index, String text) => CallMediaKey(
        roomId: '',
        participantIdentity: 'them',
        index: index,
        key: base64.encode(utf8.encode(text)),
      );
      await h.encryption.putKey(key(0, 'k0'), localIdentity: 'me');
      h.encryption.learnParticipant('PA_them', 'them');
      await h.encryption.putKey(key(1, 'k1'), localIdentity: 'me');
      h.encryption.learnParticipant('PA_again', 'them');
      await h.encryption.putKey(key(0, 'k0b'), localIdentity: 'me');

      expect(h.log, [
        'key k0 of them at 0',
        'key k0 of PA_them at 0',
        'key k1 of them at 1',
        'key k1 of PA_them at 1',
        'key k0 of PA_again at 0',
        'key k1 of PA_again at 1',
        'key k0b of them at 0',
        'key k0b of PA_them at 0',
        'key k0b of PA_again at 0',
      ]);
    });

    test('a track that comes without its stream is muted and never '
        'plays', () async {
      final h = Harness();
      final pc = await h.connection();
      final track = h.bringOn(pc, 'a', withStream: false);
      h.handed.single.enabled = true;
      await h.answer(pc);

      expect(h.log, ['track a enabled false', 'setLocalDescription answer']);
      expect(track.enabled, isFalse);
    });

    test('a closed connection disposes the cryptors of its tracks and leaves '
        'the tracks to go with it', () async {
      final h = Harness();
      final pc = await h.connection();
      h.bringOn(pc, 'a');
      await h.answer(pc);
      h.report('r1', ok);
      h.log.clear();

      await pc.close();
      await h.encryption.close();
      h.report('r1', failed);

      expect(h.log, ['close', 'r1 dispose']);
    });
  });
}
