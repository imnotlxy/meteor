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
  CallMediaKeyFeed._(this._subscription);

  final StreamSubscription<CallMediaKey> _subscription;

  static Future<CallMediaKeyFeed> start({
    required String roomId,
    required Stream<CallMediaKey> updates,
    required Future<List<CallMediaKey>> Function() known,
    required CallMediaKeySink sink,
  }) async {
    var queue = Future<void>.value();
    void put(CallMediaKey key) => queue = queue.then((_) => sink(key));
    final subscription = updates
        .where((key) => key.roomId == roomId)
        .listen(put);
    subscription.pause();
    try {
      for (final key in await known()) {
        put(key);
      }
    } finally {
      subscription.resume();
    }
    await queue;
    return CallMediaKeyFeed._(subscription);
  }

  Future<void> stop() => _subscription.cancel();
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
