// Hands the media keys of a call, as the hub hands them out, to the key
// provider of the call's LiveKit room.
import 'dart:async';
import 'dart:convert';

import 'package:livekit_client/livekit_client.dart';
import 'package:meteor/models/call_session.dart';

/// Puts one key where it belongs.
typedef CallMediaKeySink = Future<void> Function(CallMediaKey key);

/// Feeds the media keys of the call of [roomId] to [sink], in the order the
/// hub tells of them: those it [known] already, then each new one from
/// [updates]. Keys told of while the known ones load are held back until
/// those are in, so that an older key never lands after a newer one.
class CallMediaKeyFeed {
  CallMediaKeyFeed._(this._sink) {
    // Only a feed that runs has someone to tell of a failure.
    _failure.future.ignore();
  }

  final CallMediaKeySink _sink;
  late final StreamSubscription<CallMediaKey> _subscription;
  Future<void> _queue = Future.value();
  final _failure = Completer<void>();
  var _stopped = false;

  /// Fails with the error of the first key that could not be put in, after
  /// which no key is. Never completes otherwise.
  Future<void> get failure => _failure.future;

  /// Throws what [known] or putting in the known keys threw, leaving no
  /// feed behind.
  static Future<CallMediaKeyFeed> start({
    required String roomId,
    required Stream<CallMediaKey> updates,
    required Future<List<CallMediaKey>> Function() known,
    required CallMediaKeySink sink,
  }) async {
    final feed = CallMediaKeyFeed._(sink);
    feed._subscription = updates
        .where((key) => key.roomId == roomId)
        .listen(feed._put);
    feed._subscription.pause();
    try {
      for (final key in await known()) {
        feed._put(key);
      }
      feed._subscription.resume();
      await feed._queue;
      if (feed._failure.isCompleted) await feed._failure.future;
    } on Object {
      await feed.stop();
      rethrow;
    }
    return feed;
  }

  void _put(CallMediaKey key) {
    _queue = _queue.then((_) async {
      if (_stopped || _failure.isCompleted) return;
      try {
        await _sink(key);
      } on Object catch (error, stackTrace) {
        _failure.completeError(error, stackTrace);
      }
    });
  }

  /// Takes no more keys, and returns once those taken are in.
  Future<void> stop() async {
    _stopped = true;
    await _subscription.cancel();
    await _queue;
  }
}

/// A [CallMediaKeySink] for the key provider of a LiveKit room made with
/// `createMatrixRtcKeyProvider`, in which this device is [localIdentity].
/// A participant's key goes into its key ring; this device's own also
/// becomes the key its media is encrypted under, through [setOwnKeyIndex],
/// as the cryptors of tracks already published keep the index they had.
CallMediaKeySink keyProviderSink(
  KeyProvider keyProvider, {
  required String localIdentity,
  required Future<void> Function(int index) setOwnKeyIndex,
}) => (key) async {
  final identity = key.participantIdentity ?? localIdentity;
  await keyProvider.setRawKey(
    base64.decode(key.key),
    participantId: identity,
    keyIndex: key.index,
  );
  if (key.participantIdentity == null) await setOwnKeyIndex(key.index);
};
