import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart' show BaseKeyProvider;
import 'package:meteor/services/call/call_frame_encryption.dart';

class FakeKeyProvider implements rtc.KeyProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class FakeTrack implements rtc.MediaStreamTrack {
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
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class Harness {
  Harness() {
    encryption = CallFrameEncryption(
      BaseKeyProvider(
        FakeKeyProvider(),
        rtc.KeyProviderOptions(
          sharedKey: false,
          ratchetSalt: Uint8List(0),
          ratchetWindowSize: 0,
        ),
      ),
      cryptors: FakeCryptors(log),
      peerConnections: (configuration, [constraints = const {}]) async =>
          FakePeerConnection(log),
    );
  }

  final log = <String>[];
  late final CallFrameEncryption encryption;

  Future<rtc.RTCPeerConnection> connection() =>
      encryption.createPeerConnection(const {});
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
}
