// The calls of the account in front as the user interface sees them: the one
// call this device is in, with its media, and the calls ringing for the
// account. Starting, answering, declining and hanging up go through here, so
// that the call screen, the ringing cards and a room's call button agree.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:record/record.dart';

import 'call_media_controller.dart';
import 'call_session_link.dart';
import 'call_system.dart';
import 'ring_watch.dart';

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

  /// Takes the call [eventId] rang in [roomId] with as answered on this
  /// device; whether it would still ring had it not been.
  Future<bool> answer(String roomId, String eventId);

  Future<void> decline(String roomId, String eventId);

  Future<CallSlotOpened> openSlot(String roomId);

  Future<CallRoomInfo> room(String roomId);

  /// [roomId] as it reads each time sync changes it, also once it first
  /// arrives after [room] could not find it.
  Stream<CallRoomInfo> roomUpdates(String roomId);

  /// `null` for a user without a profile the account may see.
  Future<RoomMemberProfile?> member(String roomId, String userId);

  /// The picture at [avatarUrl], of a member or of [roomId] itself, scaled to
  /// [size] pixels a side; `null` when there is none to be had.
  Future<Uint8List?> avatar(String roomId, String avatarUrl, int size);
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
  Future<bool> answer(String roomId, String eventId) =>
      _hub.answerCall(roomId, eventId);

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

  @override
  Future<Uint8List?> avatar(String roomId, String avatarUrl, int size) =>
      _hub.roomAvatar(
        roomId: roomId,
        avatarUrl: avatarUrl,
        width: size,
        height: size,
      );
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
  Future<CallRoomInfo?>? _roomLoaded;

  /// Completes once the call before this one is left.
  final _previousLeft = Completer<void>();

  /// The user did not let Meteor use the microphone, so the call goes on
  /// without it.
  bool get microphoneDenied => _microphoneDenied;
  bool _microphoneDenied = false;

  /// Why joining failed, until it is tried again.
  HubErrorCode? get joinError => _joinError;
  HubErrorCode? _joinError;

  CallEnd? get end => _end;
  CallEnd? _end;

  /// The system took the call's audio, and lists where it may play in
  /// [routes].
  bool get systemAudio => _systemAudio;
  bool _systemAudio = false;

  List<TelecomRoute> get routes => _routes;
  List<TelecomRoute> _routes = const [];
  String? get currentRoute => _currentRoute;
  String? _currentRoute;

  /// The system refused the route the user last chose, until they choose
  /// again or the system tells its routes anew.
  bool get routeRefused => _routeRefused;
  bool _routeRefused = false;

  /// Nobody chose where the call plays yet: neither the user, nor the call
  /// center for them, which waits for the route it would choose to be
  /// listed.
  bool _routeUndecided = true;

  bool _othersSeen = false;
  bool _wasJoined = false;
  bool _systemActive = false;
  bool _video = false;
  bool _cameraOn = false;

  /// Whether the media holds the user's camera wish, as it does from
  /// joining on.
  bool _mediaHasCameraWish = false;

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

/// Whether the user wears a headset, going by the [routes] the system
/// lists.
bool _wearsHeadset(List<TelecomRoute> routes) => routes.any(
  (route) =>
      route.kind == TelecomRouteKind.bluetooth ||
      route.kind == TelecomRouteKind.wiredHeadset,
);

/// Where a call starts to play, of the [routes] the system lists, when the
/// user has yet to choose: a headset they wear keeps the sound, as the
/// system has it; otherwise a voice call plays at the ear and one with the
/// camera on aloud. `null` leaves the system's choice, for good with a
/// headset and otherwise until the system lists the route.
@visibleForTesting
TelecomRoute? defaultRouteOf(List<TelecomRoute> routes, {required bool video}) {
  if (_wearsHeadset(routes)) return null;
  final wanted = video ? TelecomRouteKind.speaker : TelecomRouteKind.earpiece;
  return routes.where((route) => route.kind == wanted).firstOrNull;
}

typedef CallMediaFactory = CallMediaController Function(String roomId);

/// Takes this device out of the calls Rust kept it in from before a hot
/// restart, while calls are off: no call center takes them over then, and
/// nothing would show the user they are in one.
Future<void> leaveOwnCalls(
  CallDirectory directory,
  CallSessionLink link,
) async {
  final List<CallSession> own;
  try {
    own = await directory.ownCalls();
  } on HubException {
    return;
  }
  for (final session in own) {
    try {
      await link.leave(session.roomId);
    } on HubException {
      // The delayed leave takes this device out.
    }
  }
}

/// Follows a ringing call until it stops ringing.
typedef RingWatcher = ({Future<RingEnd> end, void Function() cancel}) Function(
  IncomingCall call,
);

/// The calls of one account. Made when its session starts and disposed when
/// it ends.
class CallCenter extends ChangeNotifier {
  CallCenter({
    required this.link,
    required this._directory,
    this._microphone = const PlatformMicrophoneAccess(),
    CallMediaFactory? media,
    this._system = const NoCallSystem(),
    this.accountId,
    this._watchRing,
    this._enabled = true,
  }) : _media =
           media ??
           ((roomId) => CallMediaController(roomId: roomId, link: link));

  /// One account's commands, whichever account is in front.
  factory CallCenter.forAccount(
    AccountHub hub, {
    CallSystem system = const NoCallSystem(),
    String? dataDir,
  }) => CallCenter(
    link: HubCallSessionLink(hub),
    directory: HubCallDirectory(hub),
    system: system,
    accountId: hub.accountId,
    watchRing: dataDir == null
        ? null
        : (call) {
            final watch = RingWatch(
              dataDir: dataDir,
              accountId: hub.accountId,
              roomId: call.roomId,
              eventId: call.eventId,
            );
            return (end: watch.end, cancel: watch.cancel);
          },
  );

  final CallSessionLink link;
  final CallDirectory _directory;
  final MicrophoneAccess _microphone;
  final CallMediaFactory _media;
  final CallSystem _system;

  /// The account whose calls these are, which answers from the system's
  /// notifications name.
  final String? accountId;

  /// Without one the system hears of no ring, as nothing would end it.
  final RingWatcher? _watchRing;
  final _ringWatches = <String, _RingHold>{};

  /// The rings this center holds in the system, until it let go of them.
  final _ringsInSystem = <Future<void>>{};

  /// The holds calls turned off, by their event, until the system heard
  /// their ring stopped: a ring held anew waits for that, which would end it
  /// otherwise.
  final _ringsSwitchedOff = <String, Future<void>>{};

  /// The rings the user answered here that the system has yet to hear are
  /// answered, by their event.
  final _answersToTell = <String, Completer<void>>{};
  final _screenRequests = StreamController<void>.broadcast();

  /// The user answered from outside the app, which brings up the call
  /// screen.
  Stream<void> get screenRequests => _screenRequests.stream;

  CallDirectory get directory => _directory;

  ActiveCall? get active => _active;
  ActiveCall? _active;

  /// Whether calls are on for the user. Off, no call rings, and those the
  /// system rang for stop; the call this device is in goes on.
  bool get enabled => _enabled;
  bool _enabled;
  set enabled(bool enabled) {
    if (_disposed || _enabled == enabled) return;
    _enabled = enabled;
    if (enabled) {
      _ringInSystemWhatRings();
    } else {
      for (final MapEntry(key: eventId, value: hold) in _ringWatches.entries) {
        hold.switchOff(_system);
        final held = hold.held;
        _ringsSwitchedOff[eventId] = held;
        unawaited(
          held.whenComplete(() {
            if (_ringsSwitchedOff[eventId] == held) {
              _ringsSwitchedOff.remove(eventId);
            }
          }),
        );
      }
      _ringWatches.clear();
      _abandonAwaitedAnswer();
    }
    notifyListeners();
  }

  /// The calls ringing for the account, but for the one this device is in;
  /// none while calls are off.
  List<IncomingCall> get ringing => _enabled
      ? List.unmodifiable(
          _ringing.where((call) => call.roomId != _active?.roomId),
        )
      : const [];
  var _ringing = const <IncomingCall>[];

  /// Whether [ringing] has come from Rust yet, rather than being empty for
  /// not having loaded.
  bool get ringingKnown => _ringingKnown;
  bool _ringingKnown = false;

  /// Whether the call screen is up, which the ongoing call bar gives way to.
  bool get screenShown => _screenShown;
  bool _screenShown = false;
  set screenShown(bool shown) {
    if (_disposed || _screenShown == shown) return;
    _screenShown = shown;
    notifyListeners();
  }

  StreamSubscription<List<IncomingCall>>? _ringingUpdates;
  StreamSubscription<TelecomAction>? _systemActions;
  bool _disposed = false;

  Future<void> start() async {
    _systemActions = _system.actions.listen(_onSystemAction);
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
    await answerPending();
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
    _ringingKnown = true;
    if (_enabled) _ringInSystemWhatRings();
    final awaited = _awaitedAnswer;
    final ring = awaited == null ? null : _ringOf(awaited.pending);
    if (awaited != null && ring != null && _enabled) {
      _awaitedAnswer = null;
      unawaited(_answer(ring, into: awaited.call));
    }
    notifyListeners();
  }

  void _ringInSystemWhatRings() {
    for (final call in _ringing) {
      if (call.kind == IncomingCallKind.ring &&
          !_ringWatches.containsKey(call.eventId)) {
        _ringInSystem(call);
      }
    }
  }

  /// Rings in the system until Rust tells the ring is over, for the user to
  /// hear while the app is out of sight. The system's ring is this watch's
  /// for as long as it runs: when it ends, the ring either stops for the
  /// reason it tells or is let go of, also when the center is disposed.
  void _ringInSystem(IncomingCall call) {
    final watch = _watchRing?.call(call);
    if (watch == null) return;
    final hold = _RingHold(watch.cancel);
    _ringWatches[call.eventId] = hold;
    final end = watch.end.whenComplete(() {
      if (_ringWatches[call.eventId] == hold) _ringWatches.remove(call.eventId);
    });
    final held = hold.held = _holdRing(call, hold, end);
    _ringsInSystem.add(held);
    unawaited(held.whenComplete(() => _ringsInSystem.remove(held)));
  }

  Future<void> _holdRing(
    IncomingCall call,
    _RingHold hold,
    Future<RingEnd> end,
  ) async {
    await _ringsSwitchedOff[call.eventId];
    final ring = await _systemRing(call, hold);
    var why = RingEnd.untold;
    try {
      why = await end;
      // Rust stops the ring as soon as the user answers here, before the
      // system heard of the answer, and a ring told to stop then would end
      // the very call the system is about to be told is answered.
      if (why == RingEnd.answered) await _answersToTell[call.eventId]?.future;
    } finally {
      if (ring != null && !hold.switchedOff) {
        await (why == RingEnd.untold
            ? _system.release(ring)
            : _system.ringStopped(ring, telecomEndOfRing(why)));
      }
    }
  }

  Future<TelecomRing?> _systemRing(IncomingCall call, _RingHold hold) async {
    final name = await _callerName(call);
    if (_disposed || hold.switchedOff) return null;
    try {
      return await hold.take(
        _system,
        await _system.ring(
          TelecomCall(
            roomId: call.roomId,
            accountId: accountId,
            name: name,
            eventId: call.eventId,
            callerId: call.caller,
            video: call.intent == CallIntent.video,
            expiresAt: call.expiresAt,
          ),
        ),
      );
    } on PlatformException {
      // The ringing card in the app still tells of the call.
      return null;
    }
  }

  Future<String> _callerName(IncomingCall call) async {
    try {
      final room = await _directory.room(call.roomId);
      if (room.isDirect) return room.name;
      final caller = await _directory.member(call.roomId, call.caller);
      return caller?.displayName ?? call.caller;
    } on HubException {
      return call.caller;
    }
  }

  /// Answers the ringing call the user answered from its notification, when
  /// it rings for this account as Rust tells. Nothing else may make the app
  /// join a call and open the microphone, also not a notification's answer
  /// for a call that never rang here.
  ///
  /// Sync may bring the ring only after the app started from its
  /// notification. Until then the call screen shows the call as connecting,
  /// where the user may hang up; anything else they do with calls, too,
  /// gives up on it.
  Future<void> answerPending() async {
    final TelecomCall? pending;
    try {
      pending = await _system.pendingAnswer();
    } on PlatformException {
      return;
    }
    if (pending == null || _disposed) return;
    if (pending.accountId != null && pending.accountId != accountId) return;
    if (!_enabled) {
      unawaited(_tellAnswerAbandoned(pending.roomId));
      return;
    }
    final ring = _ringOf(pending);
    if (ring != null) {
      final answering = answer(ring);
      _screenRequests.add(null);
      await answering;
      return;
    }
    final awaited = _awaitedAnswer;
    if (awaited != null && awaited.call.roomId == pending.roomId) {
      _awaitedAnswer = (call: awaited.call, pending: pending);
      return;
    }
    final TelecomCall answered = pending;
    final call = await _replaceWith(
      pending.roomId,
      CallDirection.incoming,
      video: false,
      awaitingRing: (call) => _awaitedAnswer = (call: call, pending: answered),
    );
    if (call != null) _screenRequests.add(null);
  }

  /// The ring Rust tells of for [pending], if any.
  IncomingCall? _ringOf(TelecomCall pending) => _ringing
      .where(
        (call) =>
            call.roomId == pending.roomId && call.eventId == pending.eventId,
      )
      .firstOrNull;

  /// The call the user answered from its notification before its ring
  /// reached this account, shown as connecting until it does.
  ({ActiveCall call, TelecomCall pending})? _awaitedAnswer;

  /// Gives up on the answer awaiting its ring, along with its call if that
  /// is still the active one.
  void _abandonAwaitedAnswer() {
    final awaited = _awaitedAnswer;
    if (awaited == null) return;
    _awaitedAnswer = null;
    unawaited(_tellAnswerAbandoned(awaited.pending.roomId));
    if (_active != awaited.call) return;
    _active = null;
    notifyListeners();
    unawaited(_close(awaited.call));
  }

  /// The system shows the call over the lock screen until it hears this.
  Future<void> _tellAnswerAbandoned(String roomId) async {
    try {
      await _system.abandonAnswer(accountId, roomId);
    } on PlatformException {
      return;
    }
  }

  void _onSystemAction(TelecomAction action) {
    if (action.accountId != null && action.accountId != accountId) return;
    // Only a ring this center still holds may hear of the user declining it.
    if (_disposed && action is! TelecomDecline) return;
    final active = _active;
    final isActive = active != null && active.roomId == action.roomId;
    switch (action) {
      case TelecomHangUp() when isActive:
        unawaited(hangUp());
      case TelecomMute(:final muted) when isActive:
        unawaited(setMicrophoneEnabled(!muted));
      case TelecomRoutes(:final routes, :final current) when isActive:
        active._set(() {
          active._routes = routes;
          active._currentRoute = current;
          active._routeRefused = false;
        });
        _routeByDefault(active);
      case TelecomDecline(:final call):
        _abandonAwaitedAnswer();
        final eventId = call.eventId;
        if (eventId != null) unawaited(_declineQuietly(call.roomId, eventId));
      case TelecomAnswerPending():
        unawaited(answerPending());
      default:
        break;
    }
  }

  /// The ring goes on if declining failed, which tells the user.
  Future<void> _declineQuietly(String roomId, String eventId) async {
    try {
      await _directory.decline(roomId, eventId);
    } on HubException {
      return;
    }
  }

  void _routeByDefault(ActiveCall call) {
    if (!call._routeUndecided || call.routes.isEmpty) return;
    final route = defaultRouteOf(call.routes, video: call.cameraWanted);
    // The system may list the speaker before the earpiece.
    if (route == null && !_wearsHeadset(call.routes)) return;
    call._routeUndecided = false;
    if (route != null && route.id != call.currentRoute) {
      unawaited(_route(call, route));
    }
  }

  /// Plays the call's audio where [route] is, as the system lists it, on
  /// the user's say. Where it then plays is what the system tells.
  Future<void> setRoute(TelecomRoute route) async {
    final call = _active;
    if (call == null) return;
    call._routeUndecided = false;
    if (call._routeRefused) call._set(() => call._routeRefused = false);
    final taken = await _route(call, route);
    if (!taken && _active == call) call._set(() => call._routeRefused = true);
  }

  /// Whether the system took [route], or lost it and so tells its routes
  /// anew.
  Future<bool> _route(ActiveCall call, TelecomRoute route) async {
    try {
      await _system.route(accountId, call.roomId, route.id);
      return true;
    } on CallRouteGone {
      return true;
    } on CallRouteRefused {
      return false;
    } on PlatformException {
      return false;
    }
  }

  /// Starts the call of [roomId], which rings the others, or joins the one
  /// going on there; with the camera on only if the user asked for [video].
  Future<void> call(String roomId, {bool video = false}) =>
      _enter(roomId, CallDirection.outgoing, video: video);

  /// Answers [call] with the microphone only, whatever the caller came for:
  /// the camera comes on only when the user turns it on (MSC4196). Rust
  /// hears of the answer before anything else, so that the call does not
  /// ring again should the user hang up before the join gets anywhere.
  Future<void> answer(IncomingCall call) => _answer(call);

  /// As [answer], [into] being the call shown since the user answered from
  /// the notification, while sync had yet to bring the ring.
  Future<void> _answer(IncomingCall call, {ActiveCall? into}) async {
    final first = !_answersToTell.containsKey(call.eventId);
    if (first) _answersToTell[call.eventId] = Completer();
    unawaited(_answerHere(call));
    try {
      if (into == null) {
        await _enter(
          call.roomId,
          CallDirection.incoming,
          video: false,
          answering: call,
        );
      } else {
        await into._previousLeft.future;
        if (_current(into)) await _connect(into, answering: call);
      }
    } finally {
      // Also when the answer got nowhere, for the ring to stop then.
      if (first) _answerTold(call);
    }
  }

  void _answerTold(IncomingCall call) =>
      _answersToTell.remove(call.eventId)?.complete();

  /// The call stops ringing once Rust tells that it was declined.
  Future<void> decline(IncomingCall call) {
    _abandonAwaitedAnswer();
    return _directory.decline(call.roomId, call.eventId);
  }

  Future<CallSlotOpened> openSlot(String roomId) => _directory.openSlot(roomId);

  /// Whether [call] is still the one to get into: nothing hung it up,
  /// replaced it or ended it while an await was under way.
  bool _current(ActiveCall call) =>
      !_disposed && _active == call && call.end == null;

  /// Whether the call [invite] rang for still goes on, so that answering
  /// it joins the caller rather than starting a call that rings them.
  /// Rust's ringing counts memberships it cannot read yet, which [session]
  /// does not show.
  Future<bool> _stillRinging(IncomingCall invite, CallSession? session) async =>
      session == null ||
      othersIn(session).isNotEmpty ||
      await _answerHere(invite);

  /// Whether [invite] would still ring had it not been answered here.
  Future<bool> _answerHere(IncomingCall invite) async {
    try {
      return await _directory.answer(invite.roomId, invite.eventId);
    } on HubException {
      return _ringing.any(
        (call) =>
            call.roomId == invite.roomId && call.eventId == invite.eventId,
      );
    }
  }

  Future<void> _enter(
    String roomId,
    CallDirection direction, {
    required bool video,
    bool muted = false,
    IncomingCall? answering,
  }) async {
    final call = await _replaceWith(
      roomId,
      direction,
      video: video,
      muted: muted,
    );
    if (call != null) await _connect(call, answering: answering);
  }

  /// Makes the call of [roomId] the active one, leaving the one before;
  /// `null` if it is already, or once something else replaced it. Right as
  /// it becomes the active one, [awaitingRing] hears of it if it waits for
  /// its ring.
  Future<ActiveCall?> _replaceWith(
    String roomId,
    CallDirection direction, {
    required bool video,
    bool muted = false,
    void Function(ActiveCall call)? awaitingRing,
  }) async {
    final previous = _active;
    if (previous != null && previous.roomId == roomId && previous.end == null) {
      return null;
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
    // One awaiting its ring is in nothing yet, to be left.
    final previousAwaited =
        previous != null && _awaitedAnswer?.call == previous;
    _abandonAwaitedAnswer();
    awaitingRing?.call(call);
    notifyListeners();
    if (previous != null) {
      if (previous.end == null && !previousAwaited) {
        unawaited(_system.end(accountId, previous.roomId, TelecomEnd.local));
        await _leave(previous.media);
      }
      await _close(previous);
    }
    call._previousLeft.complete();
    if (!_current(call)) return null;
    call._roomLoaded = _loadRoom(call);
    return call;
  }

  /// Takes the call into the system and the media. A call awaiting its ring
  /// comes here only once the ring arrived, so the system and the
  /// microphone hear of nothing before.
  Future<void> _connect(ActiveCall call, {IncomingCall? answering}) async {
    // The system hears of the call before the user is asked for the
    // microphone, so that an answered call stops ringing while the question
    // is open. The system takes the microphone up once it is allowed.
    final systemAudio = await _report(call, await call._roomLoaded, answering);
    if (answering != null) _answerTold(answering);
    if (!_current(call)) return;
    call._set(() => call._systemAudio = systemAudio);
    final allowed = await _microphone.request();
    if (!_current(call)) return;
    call._set(() => call._microphoneDenied = !allowed);
    try {
      await call.media.start();
    } on HubException catch (error) {
      if (_current(call)) call._set(() => call._joinError = error.code);
      return;
    }
    if (!_current(call)) return;
    if (answering != null) {
      final goesOn = await _stillRinging(
        answering,
        call.media.state.value.session,
      );
      if (!_current(call)) return;
      if (!goesOn) {
        _ended(call, CallEnd.othersLeft);
        if (!_screenShown) unawaited(dismiss());
        return;
      }
    }
    await _join(call);
  }

  Future<void> _join(ActiveCall call) async {
    call._set(() => call._joinError = null);
    call._mediaHasCameraWish = true;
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
  Future<CallRoomInfo?> _loadRoom(ActiveCall call) async {
    CallRoomInfo? updated;
    call._roomUpdates = _directory.roomUpdates(call.roomId).listen((room) {
      updated = room;
      if (_active == call) call._set(() => call._room = room);
    });
    try {
      final room = await _directory.room(call.roomId);
      if (updated != null) return updated;
      if (_active == call) call._set(() => call._room = room);
      return room;
    } on HubException {
      // The call screen names the room by the people in it until sync
      // brings it.
      return updated;
    }
  }

  /// Whether the system took the call's audio.
  Future<bool> _report(
    ActiveCall call,
    CallRoomInfo? room,
    IncomingCall? answering,
  ) async {
    call._video = _videoOf(call);
    final reported = TelecomCall(
      roomId: call.roomId,
      accountId: accountId,
      name: room?.name ?? call.roomId,
      eventId: answering?.eventId,
      callerId: answering?.caller,
      video: call._video,
    );
    try {
      return answering != null
          ? await _system.answer(reported)
          : await _system.dial(reported);
    } on PlatformException {
      return false;
    }
  }

  void _ended(ActiveCall call, CallEnd end) {
    call._set(() => call._end = end);
    unawaited(_system.end(accountId, call.roomId, telecomEndOf(end)));
  }

  void _follow(ActiveCall call) {
    if (_active != call || call.end != null) return;
    final session = call.media.state.value.session;
    if (session == null) return;
    if (session.own.state == OwnCallState.joined) {
      call._wasJoined = true;
      if (othersIn(session).isNotEmpty) call._othersSeen = true;
    }
    if (call._othersSeen && !call._systemActive) {
      call._systemActive = true;
      unawaited(_system.activate(accountId, call.roomId));
    }
    final video = _videoOf(call);
    if (video != call._video) {
      call._video = video;
      unawaited(_system.setVideo(accountId, call.roomId, video));
    }
    final cameraOn = call.media.state.value.local.cameraOn;
    // The camera films only once the user allowed it, which may have been
    // in the system's settings beside the app, where nothing tells of it.
    if (cameraOn && !call._cameraOn) unawaited(_system.permissionsChanged());
    call._cameraOn = cameraOn;
    final end = callEndOf(
      session,
      wasJoined: call._wasJoined,
      othersSeen: call._othersSeen,
    );
    if (end == null) return;
    _ended(call, end);
    if (session.own.state case OwnCallState.joining || OwnCallState.joined) {
      unawaited(_leave(call.media));
    }
    if (!_screenShown) unawaited(dismiss());
  }

  /// Whether the system shows [call] as a video call: from when the user
  /// asks for the camera, which takes a while to send, until it is off or
  /// failed to come on. Once joined, the media's wish counts, as it turns
  /// the camera off by itself when no camera is left.
  bool _videoOf(ActiveCall call) {
    final local = call.media.state.value.local;
    final wanted = call._mediaHasCameraWish
        ? local.cameraWanted
        : call.cameraWanted;
    return local.cameraOn || (wanted && !local.cameraFailed);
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
    // The user may have allowed it in the system's settings beside the app,
    // where nothing else tells of it.
    unawaited(_system.permissionsChanged());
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
    if (enabled) _playAloudFromTheEar(call);
    await call.media.setCameraEnabled(enabled);
  }

  /// Nobody holds a phone to the ear to be seen, or to see the others.
  void _playAloudFromTheEar(ActiveCall call) {
    TelecomRoute? of(TelecomRouteKind kind) =>
        call.routes.where((route) => route.kind == kind).firstOrNull;
    final speaker = of(TelecomRouteKind.speaker);
    final atTheEar = of(TelecomRouteKind.earpiece)?.id == call.currentRoute;
    if (speaker != null && atTheEar) unawaited(_route(call, speaker));
  }

  /// Leaves the call and forgets it.
  Future<void> hangUp() async {
    final call = _active;
    if (call == null) return;
    if (_awaitedAnswer?.call == call) return _abandonAwaitedAnswer();
    _active = null;
    notifyListeners();
    if (call.end == null) {
      unawaited(_system.end(accountId, call.roomId, TelecomEnd.local));
      await _leave(call.media);
    }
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
    for (final hold in [..._ringWatches.values]) {
      hold.cancelWatch();
    }
    // The rings stay this center's until it let go of them.
    unawaited(
      Future.wait(_ringsInSystem).whenComplete(() => _systemActions?.cancel()),
    );
    unawaited(_screenRequests.close());
    unawaited(hangUp());
    super.dispose();
  }
}

/// A ring a [CallCenter] holds in the system while it watches the call.
class _RingHold {
  _RingHold(this.cancelWatch);

  final void Function() cancelWatch;
  late final Future<void> held;
  TelecomRing? _ring;

  /// Whether calls were turned off, which ended the ring in the system.
  bool get switchedOff => _switchedOff;
  bool _switchedOff = false;

  /// Ends the ring in the system whoever else holds it, such as the push
  /// that rang it first, which would ring on otherwise.
  void switchOff(CallSystem system) {
    _switchedOff = true;
    cancelWatch();
    if (_ring case final ring?) {
      unawaited(system.ringStopped(ring, TelecomEnd.missed));
    }
  }

  /// [ring] while this hold rings on, or ended at once if calls were
  /// turned off while the system rang it.
  Future<TelecomRing?> take(CallSystem system, TelecomRing? ring) async {
    if (ring == null) return null;
    if (_switchedOff) {
      await system.ringStopped(ring, TelecomEnd.missed);
      return null;
    }
    return _ring = ring;
  }
}
