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
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as rtc;
import 'package:livekit_client/livekit_client.dart';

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

  /// How decrypting a remote participant's track goes.
  void Function(Participant participant, E2EEState state)? onReceiverState;

  final _ownKey = Completer<void>();
  String? _ownIdentity;
  int _ownIndex = 0;
  final _connections = <_EncryptingPeerConnection>{};
  final _receivers = <(String, String), rtc.FrameCryptor>{};
  EventsListener<RoomEvent>? _listener;
  var _closing = false;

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
    _listener = room.createListener()
      ..on<TrackSubscribedEvent>(_onSubscribed)
      ..on<TrackUnsubscribedEvent>(
        (event) =>
            _dropReceiver(event.participant.identity, event.publication.sid),
      );
  }

  Future<void> _onSubscribed(TrackSubscribedEvent event) async {
    final publication = event.publication;
    final receiver = event.track.receiver;
    final codec = publication.mimeType.split('/').last.toLowerCase();
    // livekit_client does not encrypt AV1 either.
    if (publication.encryptionType == EncryptionType.kNone ||
        codec == 'av1' ||
        receiver == null ||
        _closing) {
      return;
    }
    final participant = event.participant;
    final cryptor = await _cryptors.createFrameCryptorForRtpReceiver(
      participantId: participant.identity,
      receiver: receiver,
      algorithm: _algorithm,
      keyProvider: keyProvider.keyProvider,
    );
    if (_closing) return _dispose(cryptor);
    _receivers[(participant.identity, publication.sid)] = cryptor;
    cryptor.onFrameCryptorStateChanged = (_, state) =>
        onReceiverState?.call(participant, _stateOf(state));
    await cryptor.setEnabled(true);
    await cryptor.setKeyIndex(keyProvider.getLatestIndex(participant.identity));
  }

  Future<void> _dropReceiver(String identity, String sid) async {
    final cryptor = _receivers.remove((identity, sid));
    if (cryptor != null) await _dispose(cryptor);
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
    for (final connection in _connections.toList()) {
      await connection.releaseSenders();
    }
    _connections.clear();
    for (final cryptor in _receivers.values.toList()) {
      await _dispose(cryptor);
    }
    _receivers.clear();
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
    for (final MapEntry(key: (identity, _), value: cryptor)
        in _receivers.entries.toList()) {
      if (identity == participantIdentity) await cryptor.setKeyIndex(keyIndex);
    }
  }

  @override
  Future<int> getKeyIndex(String? participantIdentity) async {
    if (participantIdentity == null || participantIdentity == _ownIdentity) {
      return _ownKey.isCompleted ? _ownIndex : -1;
    }
    for (final MapEntry(key: (identity, _), value: cryptor)
        in _receivers.entries) {
      if (identity == participantIdentity) return cryptor.keyIndex;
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

  static E2EEState _stateOf(rtc.FrameCryptorState state) => switch (state) {
    rtc.FrameCryptorState.FrameCryptorStateNew => E2EEState.kNew,
    rtc.FrameCryptorState.FrameCryptorStateOk => E2EEState.kOk,
    rtc.FrameCryptorState.FrameCryptorStateMissingKey => E2EEState.kMissingKey,
    rtc.FrameCryptorState.FrameCryptorStateEncryptionFailed =>
      E2EEState.kEncryptionFailed,
    rtc.FrameCryptorState.FrameCryptorStateDecryptionFailed =>
      E2EEState.kDecryptionFailed,
    rtc.FrameCryptorState.FrameCryptorStateInternalError =>
      E2EEState.kInternalError,
    rtc.FrameCryptorState.FrameCryptorStateKeyRatcheted =>
      E2EEState.kKeyRatcheted,
  };
}

/// A peer connection whose senders are encrypted before they are handed out.
class _EncryptingPeerConnection implements rtc.RTCPeerConnection {
  _EncryptingPeerConnection(this._pc, this._encryption);

  final rtc.RTCPeerConnection _pc;
  final CallFrameEncryption _encryption;

  /// The cryptors of this connection's senders, by sender id.
  final _senderCryptors = <String, rtc.FrameCryptor>{};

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
    await releaseSenders();
  }

  @override
  Future<void> dispose() async {
    await releaseSenders();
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
  Function(rtc.RTCTrackEvent event)? get onTrack => _pc.onTrack;
  @override
  set onTrack(Function(rtc.RTCTrackEvent event)? value) => _pc.onTrack = value;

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
  Future<void> setLocalDescription(rtc.RTCSessionDescription description) =>
      _pc.setLocalDescription(description);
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
