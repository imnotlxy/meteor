// What the call media controller needs of the call session in Rust, so that
// it can be driven without the hub in tests and in tool/rtc/flutter_peer.dart.
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/native/hub.dart';

abstract interface class CallSessionLink {
  Future<CallSession> session(String roomId);

  /// Changes of the calls of every room.
  Stream<CallSession> get sessions;

  Future<void> join(String roomId, CallIntent intent);

  Future<void> leave(String roomId);

  Future<CallToken> token(String roomId);

  Future<List<CallMediaKey>> keys(String roomId);

  /// New keys of the calls of every room.
  Stream<CallMediaKey> get keyUpdates;

  Future<void> mediaConnected(String roomId);
}

/// The link of one account, which a call stays with whichever account is in
/// front.
class HubCallSessionLink implements CallSessionLink {
  HubCallSessionLink(this._hub) : _events = _hub.events;

  final AccountHub _hub;
  final AccountEvents _events;

  @override
  Future<CallSession> session(String roomId) => _hub.callSession(roomId);

  @override
  Stream<CallSession> get sessions => _events.callSession;

  @override
  Future<void> join(String roomId, CallIntent intent) =>
      _hub.joinCall(roomId, intent);

  @override
  Future<void> leave(String roomId) => _hub.leaveCall(roomId);

  @override
  Future<CallToken> token(String roomId) => _hub.callLivekitToken(roomId);

  @override
  Future<List<CallMediaKey>> keys(String roomId) => _hub.callMediaKeys(roomId);

  @override
  Stream<CallMediaKey> get keyUpdates => _events.callMediaKey;

  @override
  Future<void> mediaConnected(String roomId) => _hub.callMediaConnected(roomId);
}
