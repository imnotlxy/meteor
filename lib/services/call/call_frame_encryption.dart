// Frame encryption of a call's LiveKit room under MatrixRTC keys, in place of
// livekit_client's own E2EEManager.
//
// That one gives a sender its cryptor once the track's publication is
// complete, after the offer with the track went out, and creates it disabled
// before enabling it, so the first frames of a track can reach the SFU
// unencrypted, as can those of every track it publishes again after a full
// reconnect. Here the peer connections livekit_client makes are wrapped, and
// a track added to one gets an enabled cryptor under this device's own key
// before livekit_client even has the sender, let alone negotiates it: no
// frame of a track is sent before it can be encrypted.
//
// On the receiving side, livekit_client trusts what a publisher says of its
// track and decrypts nothing that claims to be unencrypted, so anyone in the
// call could play plaintext media into it; and it enables every remote track
// it subscribes, whatever became of its frames. Here each remote track, from
// the native event that brings it on, is a reception of its own: it is
// muted at once, gets an enabled cryptor before the answer that lets the SFU
// send it goes out, and livekit_client is only handed a stand-in for it, so
// that the track plays only while livekit_client wants it to and its own
// cryptor last decrypted a frame. As livekit_client may learn whose track it
// is only later, the cryptor decrypts under the publisher's participant sid,
// into which the keys of its identity are copied once that is known.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart';
import 'package:meteor/models/call_session.dart';

import 'call_media_key_feed.dart';

/// Makes a peer connection, as livekit_client's `Engine` takes it.
typedef CallPeerConnectionCreate = Future<rtc.RTCPeerConnection> Function(
  Map<String, dynamic> configuration, [
  Map<String, dynamic> constraints,
]);

/// The room's encryption was closed while a track waited to be added.
class CallFrameEncryptionClosed implements Exception {
  const CallFrameEncryptionClosed();
}

/// The frame encryption of one LiveKit room: hand its [createPeerConnection]
/// and itself to the room's `Engine`, then [setup] the room.
class CallFrameEncryption extends E2EEManager {
  CallFrameEncryption(
    super.keyProvider, {
    rtc.FrameCryptorFactory? cryptors,
    CallPeerConnectionCreate? peerConnections,
  }) : _cryptors = cryptors ?? rtc.frameCryptorFactory,
       _peerConnections = peerConnections ?? rtc.createPeerConnection;

  final rtc.FrameCryptorFactory _cryptors;
  final CallPeerConnectionCreate _peerConnections;
  static const _algorithm = rtc.Algorithm.kAesGcm;

  /// Some participant's media started or stopped failing to decrypt.
  void Function()? onDecryptionChanged;

  final _ownKey = Completer<void>();
  String? _ownIdentity;
  int _ownIndex = 0;
  final _connections = <_EncryptingPeerConnection>{};
  Room? _room;
  EventsListener<RoomEvent>? _listener;
  var _closing = false;

  /// The identities of the remote participants, by participant sid.
  final _identities = <String, String>{};

  /// The keys put in for each remote identity, by key index.
  final _keys = <String, Map<int, Uint8List>>{};

  /// The key provider is written in this order only, so that a key copied
  /// to a participant sid never lands after a newer one with its index.
  Future<void> _keyWrites = Future.value();

  Iterable<_Reception> get _receptions =>
      _connections.expand((connection) => connection._receptions.values);

  /// Whether some media of [identity] cannot be decrypted.
  bool undecryptable(String identity) => _receptions.any(
    (reception) => reception.failing && reception.identity == identity,
  );

  Future<rtc.RTCPeerConnection> createPeerConnection(
    Map<String, dynamic> configuration, [
    Map<String, dynamic> constraints = const {},
  ]) async {
    final connection = _EncryptingPeerConnection(
      await _peerConnections(configuration, constraints),
      this,
    );
    _connections.add(connection);
    return connection;
  }

  /// This device encrypts under [index] of the keys of [identity] from now
  /// on; until the first call, tracks wait to be added.
  Future<void> useOwnKey(String identity, int index) async {
    _ownIdentity = identity;
    _ownIndex = index;
    for (final connection in _connections.toList()) {
      for (final cryptor in connection._senderCryptors.values.toList()) {
        await cryptor.setKeyIndex(index);
      }
    }
    if (!_ownKey.isCompleted) _ownKey.complete();
  }

  /// Puts [key] into the key provider, where this device is [localIdentity];
  /// a remote participant's key also goes to each participant sid of it.
  Future<void> putKey(CallMediaKey key, {required String localIdentity}) =>
      _writeKeys(() async {
        await keyProviderSink(
          keyProvider,
          localIdentity: localIdentity,
          setOwnKeyIndex: (index) => useOwnKey(localIdentity, index),
        )(key);
        final identity = key.participantIdentity;
        if (identity == null) return;
        final raw = base64.decode(key.key);
        (_keys[identity] ??= {})[key.index] = raw;
        for (final MapEntry(key: sid, value: of) in _identities.entries) {
          if (of != identity) continue;
          await keyProvider.setRawKey(
            raw,
            participantId: sid,
            keyIndex: key.index,
          );
        }
      });

  Future<void> _writeKeys(Future<void> Function() write) {
    final written = _keyWrites.then((_) => write());
    _keyWrites = written.then((_) {}, onError: (Object _) {});
    return written;
  }

  /// [identity] is the participant of [sid]: the keys it has go to [sid].
  void _learn(String sid, String identity) {
    if (_identities[sid] == identity) return;
    _identities[sid] = identity;
    // A key that does not get to the sid leaves its cryptor without one,
    // which tells as much.
    _writeKeys(() async {
      for (final MapEntry(key: index, value: raw)
          in (_keys[identity] ?? const <int, Uint8List>{}).entries) {
        await keyProvider.setRawKey(raw, participantId: sid, keyIndex: index);
      }
    }).ignore();
    if (_receptions.any((r) => r.failing && r.participantSid == sid)) {
      onDecryptionChanged?.call();
    }
  }

  /// Puts an enabled cryptor under the own key on [sender], before anything
  /// can be sent with it.
  Future<rtc.FrameCryptor> _protect(rtc.RTCRtpSender sender) async {
    await _ownKey.future;
    if (_closing) throw const CallFrameEncryptionClosed();
    final cryptor = await _cryptors.createFrameCryptorForRtpSender(
      participantId: _ownIdentity!,
      sender: sender,
      algorithm: _algorithm,
      keyProvider: keyProvider.keyProvider,
    );
    try {
      await cryptor.setKeyIndex(_ownIndex);
      await cryptor.setEnabled(true);
    } on Object {
      await _dispose(cryptor);
      rethrow;
    }
    return cryptor;
  }

  @override
  Future<void> setup(Room room) async {
    _room = room;
    for (final participant in room.remoteParticipants.values) {
      _learn(participant.sid, participant.identity);
    }
    _listener = room.createListener()
      ..on<ParticipantConnectedEvent>(
        (event) =>
            learnParticipant(event.participant.sid, event.participant.identity),
      )
      ..on<TrackPublishedEvent>(
        (event) =>
            learnParticipant(event.participant.sid, event.participant.identity),
      )
      ..on<TrackSubscribedEvent>(
        (event) =>
            learnParticipant(event.participant.sid, event.participant.identity),
      )
      ..on<TrackUnsubscribedEvent>(
        (event) => letGo(event.track.mediaStreamTrack),
      );
  }

  /// livekit_client let go of [track], one it was handed for a remote track.
  @visibleForTesting
  Future<void> letGo(rtc.MediaStreamTrack track) async {
    if (track is _ReceivedTrack) await track._reception.end();
  }

  /// [identity] is the participant of [sid], as livekit_client tells.
  @visibleForTesting
  void learnParticipant(String sid, String identity) => _learn(sid, identity);

  /// Takes on a remote track as the native layer brings it on [connection]:
  /// mutes it, ends the last reception of its receiver, and starts putting a
  /// cryptor on it; returns what livekit_client is to be handed instead.
  rtc.RTCTrackEvent _receive(
    _EncryptingPeerConnection connection,
    rtc.RTCTrackEvent event,
  ) {
    final receiver = event.receiver;
    final receiverId = receiver?.receiverId ?? event.track.id ?? '';
    unawaited(connection._receptions.remove(receiverId)?.end());
    // A LiveKit stream id is the publisher's participant sid, then the
    // track's sid.
    final participantSid = event.streams.firstOrNull?.id.split('|').first;
    final reception = _Reception(this, event.track, participantSid);
    connection._receptions[receiverId] = reception;
    reception.apply();
    if (participantSid != null) {
      final participant = _room?.remoteParticipants.values
          .where((participant) => participant.sid == participantSid)
          .firstOrNull;
      if (participant != null) _learn(participantSid, participant.identity);
    }
    if (receiver != null && participantSid != null && !_closing) {
      reception.attached = _attach(reception, receiver, participantSid);
    }
    return rtc.RTCTrackEvent(
      receiver: receiver,
      streams: event.streams,
      track: reception.track,
      transceiver: event.transceiver,
    );
  }

  Future<void> _attach(
    _Reception reception,
    rtc.RTCRtpReceiver receiver,
    String participantSid,
  ) async {
    final rtc.FrameCryptor cryptor;
    try {
      cryptor = await _cryptors.createFrameCryptorForRtpReceiver(
        participantId: participantSid,
        receiver: receiver,
        algorithm: _algorithm,
        keyProvider: keyProvider.keyProvider,
      );
    } on Object {
      return reception.decrypted(false);
    }
    if (reception.ended) return _dispose(cryptor);
    reception.cryptor = cryptor;
    cryptor.onFrameCryptorStateChanged = (_, state) {
      switch (state) {
        case rtc.FrameCryptorState.FrameCryptorStateOk ||
            rtc.FrameCryptorState.FrameCryptorStateKeyRatcheted:
          reception.decrypted(true);
        case rtc.FrameCryptorState.FrameCryptorStateMissingKey ||
            rtc.FrameCryptorState.FrameCryptorStateDecryptionFailed ||
            rtc.FrameCryptorState.FrameCryptorStateEncryptionFailed ||
            rtc.FrameCryptorState.FrameCryptorStateInternalError:
          reception.decrypted(false);
        case rtc.FrameCryptorState.FrameCryptorStateNew:
          break;
      }
    };
    try {
      await cryptor.setEnabled(true);
      await cryptor.setKeyIndex(keyProvider.getLatestIndex(participantSid));
    } on Object {
      reception.decrypted(false);
    }
  }

  /// Fails the tracks waiting to be added, while the cryptors of those that
  /// were stay on until their peer connections close.
  void abandon() {
    _closing = true;
    if (!_ownKey.isCompleted) {
      _ownKey.future.ignore();
      _ownKey.completeError(const CallFrameEncryptionClosed());
    }
  }

  /// Disposes every cryptor, once the room's peer connections are closed.
  Future<void> close() async {
    abandon();
    await _listener?.dispose();
    _listener = null;
    _room = null;
    for (final connection in _connections.toList()) {
      await connection.release();
    }
    _connections.clear();
  }

  /// Cryptors are disposed only as everything else is torn down, where
  /// nothing could be done about one that fails to.
  static Future<void> _dispose(rtc.FrameCryptor cryptor) async {
    try {
      await cryptor.dispose();
    } on Object {
      return;
    }
  }

  @override
  Future<void> setKeyIndex(int keyIndex, {String? participantIdentity}) async {
    if (participantIdentity == null || participantIdentity == _ownIdentity) {
      return useOwnKey(_ownIdentity!, keyIndex);
    }
    for (final reception in _receptions.toList()) {
      if (reception.identity != participantIdentity) continue;
      await reception.cryptor?.setKeyIndex(keyIndex);
    }
  }

  @override
  Future<int> getKeyIndex(String? participantIdentity) async {
    if (participantIdentity == null || participantIdentity == _ownIdentity) {
      return _ownKey.isCompleted ? _ownIndex : -1;
    }
    for (final reception in _receptions) {
      final cryptor = reception.cryptor;
      if (reception.identity == participantIdentity && cryptor != null) {
        return cryptor.keyIndex;
      }
    }
    return -1;
  }

  /// A call's media is never sent unencrypted in an encrypted room.
  @override
  Future<void> setEnabled(bool enabled) async {
    if (!enabled) throw UnsupportedError('frame encryption stays enabled');
  }

  @override
  bool get isDataChannelEncryptionEnabled => false;

  /// MatrixRTC encrypts no data packets.
  @override
  Future<Uint8List?> handleEncryptedData({
    required Uint8List data,
    required Uint8List iv,
    required String participantIdentity,
    required int keyIndex,
  }) async => null;
}

/// One remote track from the native event that brought it on until another
/// takes its receiver, livekit_client lets go of it, or its connection goes:
/// the cryptor that decrypts it, and whether it may play.
class _Reception {
  _Reception(this._encryption, this._native, this.participantSid);

  final CallFrameEncryption _encryption;
  final rtc.MediaStreamTrack _native;

  /// The publisher's participant sid, if the track came with its stream.
  final String? participantSid;

  /// What livekit_client is handed in place of the track.
  late final track = _ReceivedTrack(this, _native);

  /// Completes once the cryptor is on and enabled, or could not be.
  Future<void> attached = Future.value();
  rtc.FrameCryptor? cryptor;

  /// Whether livekit_client has the track enabled.
  var _wanted = true;

  /// Whether the cryptor last decrypted a frame.
  var _decrypts = false;
  var failing = false;
  var ended = false;
  bool? _played;

  String? get identity => _encryption._identities[participantSid];

  /// Sets the native track playing exactly while it may.
  void apply() {
    final play = _wanted && _decrypts && !ended;
    if (_played == play) return;
    _played = play;
    _native.enabled = play;
  }

  void decrypted(bool ok) {
    if (ended) return;
    _decrypts = ok;
    apply();
    if (failing == ok) {
      failing = !ok;
      _encryption.onDecryptionChanged?.call();
    }
  }

  /// Mutes the track for good and disposes its cryptor; [quietly] leaves the
  /// native track alone, as it goes with its connection.
  Future<void> end({bool quietly = false}) async {
    if (ended) return;
    ended = true;
    if (!quietly) apply();
    if (failing) {
      failing = false;
      _encryption.onDecryptionChanged?.call();
    }
    final cryptor = this.cryptor;
    this.cryptor = null;
    if (cryptor != null) await CallFrameEncryption._dispose(cryptor);
  }
}

/// A remote track as livekit_client gets it: enabling it only says that
/// livekit_client wants it to play, which the native track does only while
/// its reception also lets it.
class _ReceivedTrack extends rtc.MediaStreamTrack {
  _ReceivedTrack(this._reception, this._native);

  final _Reception _reception;
  final rtc.MediaStreamTrack _native;

  @override
  String? get id => _native.id;
  @override
  String? get label => _native.label;
  @override
  String? get kind => _native.kind;

  @override
  rtc.StreamTrackCallback? get onMute => _native.onMute;
  @override
  set onMute(rtc.StreamTrackCallback? value) => _native.onMute = value;
  @override
  rtc.StreamTrackCallback? get onUnMute => _native.onUnMute;
  @override
  set onUnMute(rtc.StreamTrackCallback? value) => _native.onUnMute = value;
  @override
  rtc.StreamTrackCallback? get onEnded => _native.onEnded;
  @override
  set onEnded(rtc.StreamTrackCallback? value) => _native.onEnded = value;

  @override
  bool get enabled => _reception._wanted;
  @override
  set enabled(bool enabled) {
    _reception._wanted = enabled;
    _reception.apply();
  }

  @override
  bool? get muted => _native.muted;

  @override
  Map<String, dynamic> getConstraints() => _native.getConstraints();
  @override
  Future<void> applyConstraints([Map<String, dynamic>? constraints]) =>
      _native.applyConstraints(constraints);
  @override
  Map<String, dynamic> getSettings() => _native.getSettings();
  @override
  Future<ByteBuffer> captureFrame() => _native.captureFrame();
  @override
  Future<void> stop() => _native.stop();
  @override
  // ignore: deprecated_member_use
  Future<void> dispose() => _native.dispose();
}

/// A peer connection whose senders are encrypted before they are handed out.
class _EncryptingPeerConnection implements rtc.RTCPeerConnection {
  _EncryptingPeerConnection(this._pc, this._encryption) {
    // Every remote track is taken on, whether livekit_client listens yet or
    // not.
    _pc.onTrack = (event) => _onTrack?.call(_encryption._receive(this, event));
  }

  final rtc.RTCPeerConnection _pc;
  final CallFrameEncryption _encryption;

  /// The cryptors of this connection's senders, by sender id.
  final _senderCryptors = <String, rtc.FrameCryptor>{};

  /// The receptions of this connection's remote tracks, by receiver id.
  final _receptions = <String, _Reception>{};

  Function(rtc.RTCTrackEvent event)? _onTrack;

  Future<void> _protect(rtc.RTCRtpSender sender) async {
    final rtc.FrameCryptor cryptor;
    try {
      cryptor = await _encryption._protect(sender);
    } on Object {
      // A sender left with its track would send it unencrypted with the
      // next negotiation.
      await _pc.removeTrack(sender);
      rethrow;
    }
    _senderCryptors[sender.senderId] = cryptor;
  }

  Future<void> releaseSenders() async {
    for (final cryptor in _senderCryptors.values.toList()) {
      await CallFrameEncryption._dispose(cryptor);
    }
    _senderCryptors.clear();
  }

  /// Disposes every cryptor of this connection, once it is closed.
  Future<void> release() async {
    await releaseSenders();
    final receptions = _receptions.values.toList();
    _receptions.clear();
    for (final reception in receptions) {
      await reception.end(quietly: true);
    }
  }

  /// Before an answer lets the SFU send what it offered, every track it
  /// brought decrypts or is muted; one the native layer has not told of
  /// would play as it is, so it is muted.
  Future<void> _guardAnswer() async {
    for (final reception in _receptions.values.toList()) {
      await reception.attached;
    }
    for (final receiver in await _pc.getReceivers()) {
      final reception = _receptions[receiver.receiverId];
      if (reception != null && !reception.ended) continue;
      receiver.track?.enabled = false;
    }
  }

  @override
  Future<rtc.RTCRtpTransceiver> addTransceiver({
    rtc.MediaStreamTrack? track,
    rtc.RTCRtpMediaType? kind,
    rtc.RTCRtpTransceiverInit? init,
  }) async {
    // The interface declares these non-nullable without defaults; the
    // implementations take them as nullable.
    final rtc.RTCRtpTransceiver transceiver = await Function.apply(
      _pc.addTransceiver,
      const [],
      {#track: track, #kind: kind, #init: init},
    );
    if (track != null) await _protect(transceiver.sender);
    return transceiver;
  }

  @override
  Future<rtc.RTCRtpSender> addTrack(
    rtc.MediaStreamTrack track, [
    rtc.MediaStream? stream,
  ]) async {
    final sender = stream == null
        ? await _pc.addTrack(track)
        : await _pc.addTrack(track, stream);
    await _protect(sender);
    return sender;
  }

  @override
  Future<bool> removeTrack(rtc.RTCRtpSender sender) async {
    final removed = await _pc.removeTrack(sender);
    final cryptor = _senderCryptors.remove(sender.senderId);
    if (cryptor != null) await CallFrameEncryption._dispose(cryptor);
    return removed;
  }

  @override
  Future<void> close() async {
    await _pc.close();
    await release();
  }

  @override
  Future<void> dispose() async {
    await release();
    _encryption._connections.remove(this);
    await _pc.dispose();
  }

  @override
  Function(rtc.RTCSignalingState state)? get onSignalingState =>
      _pc.onSignalingState;
  @override
  set onSignalingState(Function(rtc.RTCSignalingState state)? value) =>
      _pc.onSignalingState = value;

  @override
  Function(rtc.RTCPeerConnectionState state)? get onConnectionState =>
      _pc.onConnectionState;
  @override
  set onConnectionState(Function(rtc.RTCPeerConnectionState state)? value) =>
      _pc.onConnectionState = value;

  @override
  Function(rtc.RTCIceGatheringState state)? get onIceGatheringState =>
      _pc.onIceGatheringState;
  @override
  set onIceGatheringState(Function(rtc.RTCIceGatheringState state)? value) =>
      _pc.onIceGatheringState = value;

  @override
  Function(rtc.RTCIceConnectionState state)? get onIceConnectionState =>
      _pc.onIceConnectionState;
  @override
  set onIceConnectionState(Function(rtc.RTCIceConnectionState state)? value) =>
      _pc.onIceConnectionState = value;

  @override
  Function(rtc.RTCIceCandidate candidate)? get onIceCandidate =>
      _pc.onIceCandidate;
  @override
  set onIceCandidate(Function(rtc.RTCIceCandidate candidate)? value) =>
      _pc.onIceCandidate = value;

  @override
  Function(rtc.MediaStream stream)? get onAddStream => _pc.onAddStream;
  @override
  set onAddStream(Function(rtc.MediaStream stream)? value) =>
      _pc.onAddStream = value;

  @override
  Function(rtc.MediaStream stream)? get onRemoveStream => _pc.onRemoveStream;
  @override
  set onRemoveStream(Function(rtc.MediaStream stream)? value) =>
      _pc.onRemoveStream = value;

  @override
  Function(rtc.MediaStream stream, rtc.MediaStreamTrack track)?
  get onAddTrack => _pc.onAddTrack;
  @override
  set onAddTrack(
    Function(rtc.MediaStream stream, rtc.MediaStreamTrack track)? value,
  ) => _pc.onAddTrack = value;

  @override
  Function(rtc.MediaStream stream, rtc.MediaStreamTrack track)?
  get onRemoveTrack => _pc.onRemoveTrack;
  @override
  set onRemoveTrack(
    Function(rtc.MediaStream stream, rtc.MediaStreamTrack track)? value,
  ) => _pc.onRemoveTrack = value;

  @override
  Function(rtc.RTCDataChannel channel)? get onDataChannel => _pc.onDataChannel;
  @override
  set onDataChannel(Function(rtc.RTCDataChannel channel)? value) =>
      _pc.onDataChannel = value;

  @override
  Function()? get onRenegotiationNeeded => _pc.onRenegotiationNeeded;
  @override
  set onRenegotiationNeeded(Function()? value) =>
      _pc.onRenegotiationNeeded = value;

  @override
  Function(rtc.RTCTrackEvent event)? get onTrack => _onTrack;
  @override
  set onTrack(Function(rtc.RTCTrackEvent event)? value) => _onTrack = value;

  @override
  rtc.RTCSignalingState? get signalingState => _pc.signalingState;
  @override
  Future<rtc.RTCSignalingState?> getSignalingState() => _pc.getSignalingState();

  @override
  rtc.RTCIceGatheringState? get iceGatheringState => _pc.iceGatheringState;
  @override
  Future<rtc.RTCIceGatheringState?> getIceGatheringState() =>
      _pc.getIceGatheringState();

  @override
  rtc.RTCIceConnectionState? get iceConnectionState => _pc.iceConnectionState;
  @override
  Future<rtc.RTCIceConnectionState?> getIceConnectionState() =>
      _pc.getIceConnectionState();

  @override
  rtc.RTCPeerConnectionState? get connectionState => _pc.connectionState;
  @override
  Future<rtc.RTCPeerConnectionState?> getConnectionState() =>
      _pc.getConnectionState();

  @override
  Map<String, dynamic> get getConfiguration => _pc.getConfiguration;
  @override
  Future<void> setConfiguration(Map<String, dynamic> configuration) =>
      _pc.setConfiguration(configuration);

  @override
  Future<rtc.RTCSessionDescription> createOffer([
    Map<String, dynamic> constraints = const {},
  ]) => _pc.createOffer(constraints);
  @override
  Future<rtc.RTCSessionDescription> createAnswer([
    Map<String, dynamic> constraints = const {},
  ]) => _pc.createAnswer(constraints);

  @override
  Future<void> addStream(rtc.MediaStream stream) => _pc.addStream(stream);
  @override
  Future<void> removeStream(rtc.MediaStream stream) => _pc.removeStream(stream);

  @override
  Future<rtc.RTCSessionDescription?> getLocalDescription() =>
      _pc.getLocalDescription();
  @override
  Future<void> setLocalDescription(
    rtc.RTCSessionDescription description,
  ) async {
    if (description.type == 'answer') await _guardAnswer();
    await _pc.setLocalDescription(description);
  }

  @override
  Future<rtc.RTCSessionDescription?> getRemoteDescription() =>
      _pc.getRemoteDescription();
  @override
  Future<void> setRemoteDescription(rtc.RTCSessionDescription description) =>
      _pc.setRemoteDescription(description);

  @override
  Future<void> addCandidate(rtc.RTCIceCandidate candidate) =>
      _pc.addCandidate(candidate);
  @override
  Future<List<rtc.StatsReport>> getStats([rtc.MediaStreamTrack? track]) =>
      _pc.getStats(track);

  @override
  List<rtc.MediaStream?> getLocalStreams() => _pc.getLocalStreams();
  @override
  List<rtc.MediaStream?> getRemoteStreams() => _pc.getRemoteStreams();

  @override
  Future<rtc.RTCDataChannel> createDataChannel(
    String label,
    rtc.RTCDataChannelInit dataChannelDict,
  ) => _pc.createDataChannel(label, dataChannelDict);

  @override
  Future<void> restartIce() => _pc.restartIce();

  @override
  rtc.RTCDTMFSender createDtmfSender(rtc.MediaStreamTrack track) =>
      _pc.createDtmfSender(track);

  @override
  Future<List<rtc.RTCRtpSender>> getSenders() => _pc.getSenders();
  @override
  Future<List<rtc.RTCRtpSender>> get senders => _pc.senders;
  @override
  Future<List<rtc.RTCRtpReceiver>> getReceivers() => _pc.getReceivers();
  @override
  Future<List<rtc.RTCRtpReceiver>> get receivers => _pc.receivers;
  @override
  Future<List<rtc.RTCRtpTransceiver>> getTransceivers() =>
      _pc.getTransceivers();
  @override
  Future<List<rtc.RTCRtpTransceiver>> get transceivers => _pc.transceivers;
}
