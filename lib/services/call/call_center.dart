// The calls of the account in front as the user interface sees them: the one
// call this device is in, with its media, and the calls ringing for the
// account. Starting, answering, declining and hanging up go through here, so
// that the call screen, the ringing cards and a room's call button agree.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:record/record.dart';

import 'call_media_controller.dart';
import 'call_session_link.dart';

/// What a call needs of a room besides its call session.
class CallRoomInfo {
  final String name;
  final String? avatarUrl;
  final bool isDirect;

  const CallRoomInfo({
    required this.name,
    this.avatarUrl,
    required this.isDirect,
  });
}

/// What the call UI needs of the hub besides a call's session and media.
abstract interface class CallDirectory {
  Future<List<IncomingCall>> incomingCalls();

  /// The calls this device is joining or in, which outlive a hot restart.
  Future<List<CallSession>> ownCalls();

  /// The ringing calls, all of them, each time that changes.
  Stream<List<IncomingCall>> get incomingCallUpdates;

  Future<void> decline(String roomId, String eventId);

  Future<CallSlotOpened> openSlot(String roomId);

  Future<CallRoomInfo> room(String roomId);

  /// [roomId] as it reads each time sync changes it, also once it first
  /// arrives after [room] could not find it.
  Stream<CallRoomInfo> roomUpdates(String roomId);

  /// `null` for a user without a profile the account may see.
  Future<RoomMemberProfile?> member(String roomId, String userId);
}

class HubCallDirectory implements CallDirectory {
  HubCallDirectory(this._hub);

  final AccountHub _hub;

  @override
  Future<List<IncomingCall>> incomingCalls() => _hub.incomingCalls();

  @override
  Future<List<CallSession>> ownCalls() => _hub.ownCalls();

  @override
  Stream<List<IncomingCall>> get incomingCallUpdates =>
      _hub.events.incomingCalls;

  @override
  Future<void> decline(String roomId, String eventId) =>
      _hub.declineCall(roomId, eventId);

  @override
  Future<CallSlotOpened> openSlot(String roomId) => _hub.openCallSlot(roomId);

  @override
  Future<CallRoomInfo> room(String roomId) async {
    final details = await _hub.roomDetails(roomId);
    return CallRoomInfo(
      name: details.name,
      avatarUrl: details.avatarUrl,
      isDirect: details.isDirect,
    );
  }

  @override
  Stream<CallRoomInfo> roomUpdates(String roomId) => _hub.events
      .roomUpdates(roomId)
      .map(
        (summary) => CallRoomInfo(
          name: summary.name,
          avatarUrl: summary.avatarUrl,
          isDirect: summary.isDirect,
        ),
      );

  @override
  Future<RoomMemberProfile?> member(String roomId, String userId) async {
    final found = await _hub.roomMemberProfiles(roomId, [userId]);
    return found.profiles.where((p) => p.userId == userId).firstOrNull;
  }
}

/// Asks for the microphone where the platform makes apps ask.
abstract interface class MicrophoneAccess {
  /// Whether the app may record now, asking the user if it has not yet.
  Future<bool> request();
}

/// Android, iOS and macOS ask the user once; the desktops without such a
/// prompt let every app record.
class PlatformMicrophoneAccess implements MicrophoneAccess {
  const PlatformMicrophoneAccess();

  @override
  Future<bool> request() async {
    if (!(Platform.isAndroid || Platform.isIOS || Platform.isMacOS)) {
      return true;
    }
    final recorder = AudioRecorder();
    try {
      return await recorder.hasPermission();
    } finally {
      unawaited(recorder.dispose());
    }
  }
}

enum CallDirection { outgoing, incoming }

/// Why a call this device was in is over, other than the user hanging up.
enum CallEnd {
  /// Everyone else left.
  othersLeft,

  /// Another device of the user, or a moderator, ended this one's
  /// membership.
  removedElsewhere,

  /// The room was closed for calls.
  slotClosed,

  /// Whoever this device rang declined.
  declined,

  /// The ring this device sent ran out with nobody answering.
  unanswered,
}

/// The call this device is in, or is getting into.
class ActiveCall extends ChangeNotifier {
  ActiveCall._({
    required this.roomId,
    required this.direction,
    required this.media,
    required bool camera,
    this._muted = false,
  }) : _cameraWanted = camera;

  final String roomId;
  final CallDirection direction;
  final CallMediaController media;

  /// The camera as the user last asked for it: on if they started or
  /// joined with it, then as they last turned it on or off in the call.
  /// Joining again after a failure follows this, never the first choice.
  bool get cameraWanted => _cameraWanted;
  bool _cameraWanted;

  /// The user turned the microphone off, which joining again keeps.
  bool _muted;

  CallRoomInfo? get room => _room;
  CallRoomInfo? _room;
  StreamSubscription<CallRoomInfo>? _roomUpdates;

  /// The user did not let Meteor use the microphone, so the call goes on
  /// without it.
  bool get microphoneDenied => _microphoneDenied;
  bool _microphoneDenied = false;

  /// Why joining failed, until it is tried again.
  HubErrorCode? get joinError => _joinError;
  HubErrorCode? _joinError;

  CallEnd? get end => _end;
  CallEnd? _end;

  bool _othersSeen = false;
  bool _wasJoined = false;

  void _set(void Function() change) {
    change();
    notifyListeners();
  }
}

/// The participants of [session] other than this device.
List<CallParticipant> othersIn(CallSession session) =>
    session.participants.where((p) => !p.isOwnDevice).toList();

/// Why the call of [session] is over for this device, which was in it
/// ([wasJoined]) and saw others in it ([othersSeen]); `null` while it is
/// not.
@visibleForTesting
CallEnd? callEndOf(
  CallSession session, {
  required bool wasJoined,
  required bool othersSeen,
}) {
  final own = session.own;
  if (own.state == OwnCallState.ended) {
    return switch (own.endReason) {
      CallEndReason.slotClosed => CallEnd.slotClosed,
      CallEndReason.removedElsewhere || null => CallEnd.removedElsewhere,
    };
  }
  final ringEnd = switch (session.ring?.state) {
    OutgoingRingState.declined => CallEnd.declined,
    OutgoingRingState.unanswered => CallEnd.unanswered,
    OutgoingRingState.ringing || null => null,
  };
  if (ringEnd != null) return ringEnd;
  if (own.state != OwnCallState.joined) {
    return wasJoined && own.state == OwnCallState.idle
        ? CallEnd.removedElsewhere
        : null;
  }
  if (othersSeen && othersIn(session).isEmpty) return CallEnd.othersLeft;
  return null;
}

typedef CallMediaFactory = CallMediaController Function(String roomId);

/// The calls of one account. Made when its session starts and disposed when
/// it ends.
class CallCenter extends ChangeNotifier {
  CallCenter({
    required this.link,
    required this._directory,
    this._microphone = const PlatformMicrophoneAccess(),
    CallMediaFactory? media,
  }) : _media =
           media ??
           ((roomId) => CallMediaController(roomId: roomId, link: link));

  /// One account's commands, whichever account is in front.
  factory CallCenter.forAccount(AccountHub hub) => CallCenter(
    link: HubCallSessionLink(hub),
    directory: HubCallDirectory(hub),
  );

  final CallSessionLink link;
  final CallDirectory _directory;
  final MicrophoneAccess _microphone;
  final CallMediaFactory _media;

  CallDirectory get directory => _directory;

  ActiveCall? get active => _active;
  ActiveCall? _active;

  /// The calls ringing for the account, but for the one this device is in.
  List<IncomingCall> get ringing => List.unmodifiable(
    _ringing.where((call) => call.roomId != _active?.roomId),
  );
  var _ringing = const <IncomingCall>[];

  /// Whether the call screen is up, which the ongoing call bar gives way to.
  bool get screenShown => _screenShown;
  bool _screenShown = false;
  set screenShown(bool shown) {
    if (_disposed || _screenShown == shown) return;
    _screenShown = shown;
    notifyListeners();
  }

  StreamSubscription<List<IncomingCall>>? _ringingUpdates;
  bool _disposed = false;

  Future<void> start() async {
    final updates = _directory.incomingCallUpdates.listen(_setRinging);
    _ringingUpdates = updates;
    // What arrives while the list loads is newer than it.
    updates.pause();
    try {
      _setRinging(await _directory.incomingCalls());
    } on HubException {
      // The next change brings the whole list.
    } finally {
      updates.resume();
    }
    await _adoptOwnCalls();
  }

  /// Takes over the call Rust keeps this device in from before a hot
  /// restart: its media connects again, with the microphone off, as whether
  /// the user had muted it went with the restart. Rust's calls beyond the
  /// one the call center can hold are left.
  Future<void> _adoptOwnCalls() async {
    final List<CallSession> own;
    try {
      own = await _directory.ownCalls();
    } on HubException {
      return;
    }
    if (_disposed) return;
    for (final session in own) {
      if (_active == null) {
        await _adopt(session);
      } else if (_active?.roomId != session.roomId) {
        await _leaveRoom(session.roomId);
      }
    }
  }

  Future<void> _adopt(CallSession session) async {
    final media = _media(session.roomId);
    final call = ActiveCall._(
      roomId: session.roomId,
      direction: session.ring == null
          ? CallDirection.incoming
          : CallDirection.outgoing,
      media: media,
      // Like the microphone, the camera stays off until the user turns it
      // on again.
      camera: false,
      muted: true,
    );
    _active = call;
    media.state.addListener(() => _follow(call));
    notifyListeners();
    unawaited(_loadRoom(call));
    await media.setMicrophoneEnabled(false);
    if (!_current(call)) return;
    try {
      await media.start();
    } on HubException catch (error) {
      if (_current(call)) call._set(() => call._joinError = error.code);
    }
  }

  Future<void> _leaveRoom(String roomId) async {
    try {
      await link.leave(roomId);
    } on HubException {
      // As in [_leave]: the delayed leave takes this device out.
    }
  }

  void _setRinging(List<IncomingCall> calls) {
    if (_disposed) return;
    _ringing = calls;
    notifyListeners();
  }

  /// Starts the call of [roomId], which rings the others, or joins the one
  /// going on there; with the camera on only if the user asked for [video].
  Future<void> call(String roomId, {bool video = false}) =>
      _enter(roomId, CallDirection.outgoing, video: video);

  /// Answers [call] with the microphone only, whatever the caller came for:
  /// the camera comes on only when the user turns it on (MSC4196).
  Future<void> answer(IncomingCall call) => _enter(
    call.roomId,
    CallDirection.incoming,
    video: false,
    answering: call,
  );

  /// The call stops ringing once Rust tells that it was declined.
  Future<void> decline(IncomingCall call) =>
      _directory.decline(call.roomId, call.eventId);

  Future<CallSlotOpened> openSlot(String roomId) => _directory.openSlot(roomId);

  /// Whether [call] is still the one to get into: nothing hung it up,
  /// replaced it or ended it while an await was under way.
  bool _current(ActiveCall call) =>
      !_disposed && _active == call && call.end == null;

  /// Whether the call [invite] rang for still goes on, so that answering
  /// it joins the caller rather than starting a call that rings them.
  /// Rust's ringing list counts memberships it cannot read yet, which
  /// [session] does not show.
  bool _stillRinging(IncomingCall invite, CallSession? session) =>
      session == null ||
      othersIn(session).isNotEmpty ||
      _ringing.any(
        (call) =>
            call.roomId == invite.roomId && call.eventId == invite.eventId,
      );

  Future<void> _enter(
    String roomId,
    CallDirection direction, {
    required bool video,
    bool muted = false,
    IncomingCall? answering,
  }) async {
    final previous = _active;
    if (previous != null && previous.roomId == roomId && previous.end == null) {
      return;
    }
    // The new call is the active one at once, so that the call screen
    // shows it while the previous one is left.
    final media = _media(roomId);
    final call = ActiveCall._(
      roomId: roomId,
      direction: direction,
      media: media,
      camera: video,
      muted: muted,
    );
    _active = call;
    media.state.addListener(() => _follow(call));
    notifyListeners();
    if (previous != null) {
      if (previous.end == null) await _leave(previous.media);
      await _close(previous);
      if (!_current(call)) return;
    }
    unawaited(_loadRoom(call));
    final allowed = await _microphone.request();
    if (!_current(call)) return;
    call._set(() => call._microphoneDenied = !allowed);
    try {
      await media.start();
    } on HubException catch (error) {
      if (_current(call)) call._set(() => call._joinError = error.code);
      return;
    }
    if (!_current(call)) return;
    if (answering != null &&
        !_stillRinging(answering, media.state.value.session)) {
      call._set(() => call._end = CallEnd.othersLeft);
      if (!_screenShown) unawaited(dismiss());
      return;
    }
    await _join(call);
  }

  Future<void> _join(ActiveCall call) async {
    call._set(() => call._joinError = null);
    try {
      await call.media.join(
        call.cameraWanted ? CallIntent.video : CallIntent.audio,
        microphone: !call.microphoneDenied && !call._muted,
        camera: call.cameraWanted,
      );
    } on HubException catch (error) {
      if (_active == call) call._set(() => call._joinError = error.code);
    }
  }

  /// Follows the room of [call] from the start, as a call taken over at
  /// startup may be in a room sync has yet to bring.
  Future<void> _loadRoom(ActiveCall call) async {
    var updated = false;
    call._roomUpdates = _directory.roomUpdates(call.roomId).listen((room) {
      updated = true;
      if (_active == call) call._set(() => call._room = room);
    });
    try {
      final room = await _directory.room(call.roomId);
      if (_active == call && !updated) call._set(() => call._room = room);
    } on HubException {
      // The call screen names the room by the people in it until sync
      // brings it.
    }
  }

  void _follow(ActiveCall call) {
    if (_active != call || call.end != null) return;
    final session = call.media.state.value.session;
    if (session == null) return;
    if (session.own.state == OwnCallState.joined) {
      call._wasJoined = true;
      if (othersIn(session).isNotEmpty) call._othersSeen = true;
    }
    final end = callEndOf(
      session,
      wasJoined: call._wasJoined,
      othersSeen: call._othersSeen,
    );
    if (end == null) return;
    call._set(() => call._end = end);
    if (session.own.state case OwnCallState.joining || OwnCallState.joined) {
      unawaited(_leave(call.media));
    }
    if (!_screenShown) unawaited(dismiss());
  }

  /// Joins again after joining failed, or connects the media again after
  /// it failed.
  Future<void> retry() async {
    final call = _active;
    if (call == null) return;
    if (call.media.state.value.session == null) {
      // The session never loaded, so the media follows nothing yet.
      _active = null;
      await _close(call);
      return _enter(
        call.roomId,
        call.direction,
        video: call.cameraWanted,
        muted: call._muted,
      );
    }
    if (call.joinError != null ||
        call.media.state.value.session?.own.state == OwnCallState.failed) {
      await _join(call);
    } else {
      await call.media.retry();
    }
  }

  /// Asks for the microphone again after the user did not allow it, and
  /// turns it on once allowed.
  Future<void> allowMicrophone() async {
    final call = _active;
    if (call == null) return;
    final allowed = await _microphone.request();
    if (_active != call) return;
    call._set(() => call._microphoneDenied = !allowed);
    if (!allowed) return;
    call._muted = false;
    await call.media.setMicrophoneEnabled(true);
  }

  Future<void> setMicrophoneEnabled(bool enabled) async {
    final call = _active;
    if (call == null || (enabled && call.microphoneDenied)) return;
    call._muted = !enabled;
    await call.media.setMicrophoneEnabled(enabled);
  }

  /// Only ever on the user's say: nothing else turns the camera on.
  Future<void> setCameraEnabled(bool enabled) async {
    final call = _active;
    if (call == null) return;
    call._cameraWanted = enabled;
    await call.media.setCameraEnabled(enabled);
  }

  /// Leaves the call and forgets it.
  Future<void> hangUp() async {
    final call = _active;
    if (call == null) return;
    _active = null;
    notifyListeners();
    if (call.end == null) await _leave(call.media);
    await _close(call);
  }

  /// Forgets a call that is over.
  Future<void> dismiss() async {
    final call = _active;
    if (call == null || call.end == null) return;
    _active = null;
    notifyListeners();
    await _close(call);
  }

  Future<void> _leave(CallMediaController media) async {
    try {
      await media.leave();
    } on HubException {
      // Leaving failed for good only if the account is gone, and with it
      // the call; otherwise the delayed leave takes this device out.
    }
  }

  Future<void> _close(ActiveCall call) async {
    unawaited(call._roomUpdates?.cancel());
    await call.media.dispose();
    call.dispose();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_ringingUpdates?.cancel());
    unawaited(hangUp());
    super.dispose();
  }
}
