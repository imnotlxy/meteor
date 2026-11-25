import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart'
    show MediaDevice, VideoTrack;
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/call/call_alerts.dart';
import 'package:meteor/services/call/call_center.dart';
import 'package:meteor/services/call/call_media_controller.dart';
import 'package:meteor/services/call/call_media_devices.dart';
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/call/call_panel.dart';
import 'package:meteor/services/call/call_panel_alerts.dart';
import 'package:meteor/services/call/call_session_link.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/call/ring_watch.dart';
import 'package:meteor/services/call/screen_share_platform.dart';
import 'package:meteor/services/native/hub.dart';

const dm = '!dm:x';
const me = '@me:x';
const bob = '@bob:x';

CallParticipant participant(
  String userId, {
  bool own = false,
  DateTime? joinedAt,
}) => CallParticipant(
  userId: userId,
  deviceId: own ? 'MINE' : 'THEIRS',
  memberId: '$userId-member',
  intent: CallIntent.audio,
  livekitIdentities: ['$userId-identity'],
  isOwnDevice: own,
  joinedAt: joinedAt ?? DateTime(2026, 11, 8, 12),
);

CallSession callSession({
  OwnCallState own = OwnCallState.idle,
  List<String> others = const [],
  bool encrypted = true,
  CallSlotStatus slot = CallSlotStatus.open,
  bool canOpen = false,
  bool canJoin = true,
  bool mayPublish = true,
  bool membersMayPublish = true,
  bool canOpenToMembers = false,
  bool? sfu,
  HubErrorCode? errorCode,
  CallEndReason? endReason,
  OutgoingRingState? ring,
  String roomId = dm,
}) => CallSession(
  roomId: roomId,
  slot: CallSlot(status: slot, canOpen: canOpen),
  mediaEncrypted: encrypted,
  participants: [
    if (own == OwnCallState.joined) participant(me, own: true),
    for (final other in others) participant(other),
  ],
  own: OwnCall(state: own, errorCode: errorCode, endReason: endReason),
  canJoin: canJoin,
  membership: CallMembership(
    mayPublish: mayPublish,
    membersMayPublish: membersMayPublish,
    canOpenToMembers: canOpenToMembers,
  ),
  capabilities: sfu == null
      ? null
      : CallCapabilities(delayedLeave: true, stickyMembership: true, sfu: sfu),
  ring: ring == null
      ? null
      : OutgoingRing(
          eventId: r'$sent',
          state: ring,
          expiresAt: DateTime(2026, 11, 8, 12, 1, 30),
        ),
);

CallMediaParticipant peerMedia({
  String userId = bob,
  bool audioMuted = false,
  bool audioPublished = true,
  bool unverified = false,
  bool undecryptable = false,
  bool speaking = false,
  bool video = false,
  VideoTrack? videoTrack,
  bool screenShare = false,
  bool screenShareMuted = false,
}) => CallMediaParticipant(
  member: participant(userId),
  identity: '$userId-identity',
  unverifiedDevice: unverified,
  audioPublished: audioPublished,
  audioMuted: audioMuted,
  videoPublished: video || videoTrack != null,
  video: videoTrack,
  speaking: speaking,
  undecryptable: undecryptable,
  screenSharePublished: screenShare,
  screenShareMuted: screenShareMuted,
);

/// A camera for the widgets, which only hand it on to a renderer.
class FakeVideoTrack implements VideoTrack {
  FakeVideoTrack(this.label);

  final String label;

  @override
  String toString() => 'FakeVideoTrack($label)';

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Media on the SFU that no membership of the call claims.
CallMediaParticipant unknownMedia(String identity, {bool video = false}) =>
    CallMediaParticipant(
      member: null,
      identity: identity,
      unverifiedDevice: false,
      audioPublished: true,
      videoPublished: video,
    );

CallMediaState mediaState({
  CallSession? session,
  CallMediaPhase phase = CallMediaPhase.idle,
  CallMediaFailure? failure,
  List<CallMediaParticipant> participants = const [],
  Uri? sfu,
  bool microphoneWanted = true,
  bool microphoneFailed = false,
  bool cameraWanted = false,
  bool cameraFailed = false,
  bool screenShareOn = false,
  bool screenShareFailed = false,
  bool screenShareDenied = false,
  CallMediaDevices devices = const CallMediaDevices(
    choice: CallDeviceChoice(audioInput: true, audioOutput: true),
  ),
}) => CallMediaState(
  phase: phase,
  failure: failure,
  session: session,
  encrypted: session?.mediaEncrypted,
  sfu: sfu,
  local: CallMediaLocal(
    microphoneWanted: microphoneWanted,
    microphoneOn: microphoneWanted,
    microphoneFailed: microphoneFailed,
    cameraWanted: cameraWanted,
    cameraOn: cameraWanted && !cameraFailed,
    cameraFailed: cameraFailed,
    screenShareOn: screenShareOn,
    screenShareFailed: screenShareFailed,
    screenShareDenied: screenShareDenied,
  ),
  participants: participants,
  devices: devices,
);

/// A call's media as the call center drives it, which tests move through
/// the states the real controller would tell of.
class FakeCallMedia implements CallMediaController {
  FakeCallMedia(this.roomId, this.log);

  @override
  final String roomId;
  final List<String> log;
  final ValueNotifier<CallMediaState> _state = ValueNotifier(mediaState());
  HubException? joinError;
  HubException? startError;

  /// What the session reads as once started, as the real media tells.
  CallSession? started;

  /// Holds [start] up until completed, as a slow session query does.
  Completer<void>? startGate;
  var disposed = false;

  void tell(CallMediaState state) => _state.value = state;

  @override
  ValueListenable<CallMediaState> get state => _state;

  @override
  Future<void> start() async {
    log.add('start $roomId');
    await startGate?.future;
    final error = startError;
    if (error != null) throw error;
    final session = started;
    if (session != null) tell(mediaState(session: session));
  }

  @override
  Future<void> join(
    CallIntent intent, {
    bool microphone = true,
    bool camera = false,
  }) async {
    log.add('join $roomId ${intent.name} mic=$microphone camera=$camera');
    final error = joinError;
    if (error != null) throw error;
  }

  @override
  Future<void> leave() async => log.add('leave $roomId');

  @override
  Future<void> retry() async => log.add('retry media $roomId');

  @override
  Future<void> setMicrophoneEnabled(bool enabled) async =>
      log.add('microphone $enabled');

  @override
  Future<void> setCameraEnabled(bool enabled) async =>
      log.add('camera $enabled');

  @override
  Future<void> useDevice(MediaDevice device) async =>
      log.add('use ${device.deviceId}');

  @override
  ScreenSharePlatform screenSharing = const ScreenSharePlatform(
    picker: ScreenSharePicker.app,
  );

  var screenSources = <ScreenShareSource>[];

  @override
  Future<List<ScreenShareSource>> screenShareSources() async {
    log.add('list screens');
    return screenSources;
  }

  @override
  Future<void> setScreenShareEnabled(bool enabled, {String? source}) async =>
      log.add('screen share $enabled${source == null ? '' : ' $source'}');

  @override
  Future<void> dispose() async {
    disposed = true;
    log.add('dispose $roomId');
  }
}

class FakeLink implements CallSessionLink {
  final sessionsByRoom = <String, CallSession>{};
  final updates = StreamController<CallSession>.broadcast();

  void tell(CallSession session) {
    sessionsByRoom[session.roomId] = session;
    updates.add(session);
  }

  @override
  Future<CallSession> session(String roomId) async =>
      sessionsByRoom[roomId] ?? callSession(roomId: roomId);

  @override
  Stream<CallSession> get sessions => updates.stream;

  @override
  Future<void> join(String roomId, CallIntent intent) async {}

  @override
  Future<void> leave(String roomId) async => left.add(roomId);

  final left = <String>[];

  @override
  Future<CallToken> token(String roomId) => throw UnimplementedError();

  @override
  Future<List<CallMediaKey>> keys(String roomId) async => const [];

  @override
  Stream<CallMediaKey> get keyUpdates => const Stream.empty();

  @override
  Future<void> mediaConnected(String roomId) async {}
}

class FakeDirectory implements CallDirectory {
  FakeDirectory(this.log);

  final List<String> log;
  var incoming = <IncomingCall>[];
  var own = <CallSession>[];
  final incomingUpdates = StreamController<List<IncomingCall>>.broadcast();
  HubException? declineError;
  HubException? openError;
  var rooms = <String, CallRoomInfo>{
    dm: const CallRoomInfo(name: 'Bob', isDirect: true),
  };
  var members = <String, RoomMemberProfile>{
    bob: const RoomMemberProfile(userId: bob, displayName: 'Bob'),
  };

  void ring(List<IncomingCall> calls) {
    incoming = calls;
    incomingUpdates.add(calls);
  }

  @override
  Future<List<IncomingCall>> incomingCalls() async => incoming;

  @override
  Future<List<CallSession>> ownCalls() async => own;

  @override
  Stream<List<IncomingCall>> get incomingCallUpdates => incomingUpdates.stream;

  /// As Rust tells: whether the call still rings, answered or not.
  @override
  Future<bool> answer(String roomId, String eventId) async {
    log.add('answer $roomId $eventId');
    return incoming.any(
      (call) => call.roomId == roomId && call.eventId == eventId,
    );
  }

  @override
  Future<void> decline(String roomId, String eventId) async {
    log.add('decline $roomId $eventId');
    final error = declineError;
    if (error != null) throw error;
  }

  @override
  Future<CallSlotOpened> openSlot(String roomId) async {
    log.add('open slot $roomId');
    final error = openError;
    if (error != null) throw error;
    return const CallSlotOpened(membersMayPublish: true);
  }

  /// What looking a room up waits for, if anything.
  Future<void>? roomLookup;

  @override
  Future<CallRoomInfo> room(String roomId) async {
    await roomLookup;
    return rooms[roomId] ?? (throw const HubException('no such room'));
  }

  final roomChanges = StreamController<(String, CallRoomInfo)>.broadcast();

  /// Sync bringing [roomId], or changing it, as [room].
  void changeRoom(String roomId, CallRoomInfo room) {
    rooms[roomId] = room;
    roomChanges.add((roomId, room));
  }

  @override
  Stream<CallRoomInfo> roomUpdates(String roomId) => roomChanges.stream
      .where((change) => change.$1 == roomId)
      .map((change) => change.$2);

  /// Holds [member] up until completed, as a slow profile query does.
  Completer<void>? memberGate;

  @override
  Future<RoomMemberProfile?> member(String roomId, String userId) async {
    await memberGate?.future;
    return members[userId];
  }

  /// The pictures served, by avatar URL.
  var avatars = <String, Uint8List>{};

  @override
  Future<Uint8List?> avatar(String roomId, String avatarUrl, int size) async {
    log.add('avatar $roomId $avatarUrl $size');
    return avatars[avatarUrl];
  }
}

class FakeMicrophone implements MicrophoneAccess {
  FakeMicrophone(this.log);

  final List<String> log;
  var allowed = true;

  /// Holds the answer back until completed, as a permission dialog does.
  Completer<void>? dialog;

  @override
  Future<bool> request() async {
    log.add('ask microphone');
    await dialog?.future;
    return allowed;
  }
}

IncomingCall incoming({
  String roomId = dm,
  String eventId = r'$ring',
  String caller = bob,
  IncomingCallKind kind = IncomingCallKind.ring,
  CallIntent? intent = CallIntent.audio,
}) => IncomingCall(
  roomId: roomId,
  eventId: eventId,
  caller: caller,
  kind: kind,
  intent: intent,
  expiresAt: DateTime(2030),
);

/// The system's side of calls, which logs what it hears apart from the
/// call center's other doings.
class FakeCallSystem implements CallSystem {
  final log = <String>[];
  final actionController = StreamController<TelecomAction>.broadcast();
  var takesAudio = true;
  TelecomCall? pending;

  /// The calls dialed or answered, as the call center told them.
  final reported = <TelecomCall>[];

  @override
  Future<bool> dial(TelecomCall call) async {
    log.add('dial ${call.roomId} ${call.name}');
    reported.add(call);
    return takesAudio;
  }

  /// What the system takes the answer of a call after, if not at once.
  Future<void>? answering;

  @override
  Future<bool> answer(TelecomCall call) async {
    log.add('answer ${call.roomId} ${call.eventId}');
    reported.add(call);
    await answering;
    if (pending?.roomId == call.roomId) pending = null;
    return takesAudio;
  }

  var _claims = 0;

  /// Whose ring each call is, as the call center told it.
  final rang = <TelecomCall>[];

  /// What the system answers a ring after, if not at once.
  Future<void>? ringing;

  /// The holds on each call ringing in the system, by its event: as in
  /// Telecom, a call rings until it is stopped or nobody holds it.
  final holds = <String, Set<int>>{};

  /// Another engine, such as the push's, holds the ring of [eventId].
  void holdElsewhere(String eventId) =>
      holds.putIfAbsent(eventId, () => {}).add(0);

  @override
  Future<TelecomRing?> ring(TelecomCall call) async {
    log.add('ring ${call.roomId} ${call.eventId} ${call.name}');
    await ringing;
    rang.add(call);
    final claim = ++_claims;
    holds.putIfAbsent(call.eventId ?? '', () => {}).add(claim);
    return TelecomRing(call, claim, isNew: true);
  }

  @override
  Future<void> activate(String? accountId, String roomId) async =>
      log.add('activate $roomId');

  @override
  Future<void> setVideo(String? accountId, String roomId, bool video) async =>
      log.add('video $roomId $video');

  /// How often the call center had the system look at the permissions anew.
  var permissionChecks = 0;

  @override
  Future<void> permissionsChanged() async => permissionChecks++;

  @override
  Future<void> route(String? accountId, String roomId, String routeId) async {
    log.add('route $roomId $routeId');
    final failure = routeFailure;
    if (failure != null) throw failure;
  }

  /// What the system answers a route asked for with, if not by taking it.
  Exception? routeFailure;

  @override
  Future<void> end(String? accountId, String roomId, TelecomEnd end) async =>
      log.add('end $roomId ${end.name}');

  @override
  Future<void> ringStopped(TelecomRing ring, TelecomEnd end) async {
    log.add(
      'ring stopped ${ring.call.roomId} ${ring.call.eventId} ${end.name}',
    );
    holds.remove(ring.call.eventId);
  }

  @override
  Future<void> release(TelecomRing ring) async {
    log.add('release ${ring.call.roomId} ${ring.call.eventId}');
    final eventId = ring.call.eventId;
    final held = holds[eventId]?..remove(ring.claim);
    if (held != null && held.isEmpty) holds.remove(eventId);
  }

  @override
  Future<TelecomCall?> pendingAnswer() async => pending;

  @override
  Future<void> abandonAnswer(String? accountId, String roomId) async {
    log.add('abandon answer $roomId');
    if (pending?.roomId == roomId) pending = null;
  }

  @override
  Stream<TelecomAction> get actions => actionController.stream;
}

/// A call center over fakes, with each media it made by room.
class CallHarness {
  CallHarness({String? accountId = me}) {
    directory = FakeDirectory(log);
    microphone = FakeMicrophone(log);
    center = CallCenter(
      link: link,
      directory: directory,
      microphone: microphone,
      media: (roomId) {
        final made = FakeCallMedia(roomId, log);
        configure?.call(made);
        media.add(made);
        return made;
      },
      system: system,
      accountId: accountId,
      watchRing: (call) {
        final watch = Completer<RingEnd>();
        ringWatches[call.eventId] = watch;
        return (
          end: watch.future,
          cancel: () {
            if (!watch.isCompleted) watch.complete(RingEnd.untold);
          },
        );
      },
    );
  }

  final system = FakeCallSystem();

  /// The ring watch of each ringing call by its event, which the test ends.
  final ringWatches = <String, Completer<RingEnd>>{};

  final log = <String>[];
  final link = FakeLink();
  late final FakeDirectory directory;
  late final FakeMicrophone microphone;
  late final CallCenter center;
  final media = <FakeCallMedia>[];

  /// Applied to each media as it is made.
  void Function(FakeCallMedia media)? configure;
}

/// The call of [callId] as its notification names it, by default one of the
/// harness's account in the DM.
NotifiedCall notified(
  String callId, {
  String roomId = dm,
  String? accountId = me,
}) => (accountId: accountId, roomId: roomId, callId: callId);

/// The desktop's notifications of calls, which tests press the buttons of.
class FakeCallNotifications implements CallNotifications {
  FakeCallNotifications(this.log, {this.ringsForCalls = false});

  final List<String> log;

  @override
  final bool ringsForCalls;

  @override
  CallNotificationHandlers? callHandlers;

  CallNotificationLabels? lastLabels;

  /// What each call's notification up says, by call.
  final shown = <String, ({String title, String body, bool ringsHere})>{};

  /// The call each notification up names, by call.
  final named = <String, NotifiedCall>{};

  /// Whether the desktop refuses the notifications, as one whose
  /// notifications could not start.
  bool refuses = false;

  /// Holds each notification on its way to the desktop until completed.
  Completer<void>? showGate;

  @override
  Future<bool> showCall({
    required NotifiedCall call,
    required String title,
    required String body,
    required CallNotificationLabels labels,
    required bool ringsHere,
  }) async {
    await showGate?.future;
    if (refuses) return false;
    final callId = call.callId;
    log.add('notify $callId');
    lastLabels = labels;
    shown[callId] = (title: title, body: body, ringsHere: ringsHere);
    named[callId] = call;
    return true;
  }

  @override
  Future<void> closeCall(String callId) async {
    log.add('withdraw $callId');
    shown.remove(callId);
    named.remove(callId);
  }
}

class FakeRingtone implements Ringtone {
  FakeRingtone(this.log);

  final List<String> log;
  var playing = false;

  @override
  Future<void> start() async {
    log.add('ring');
    playing = true;
  }

  @override
  Future<void> stop() async {
    log.add('stop ringing');
    playing = false;
  }
}

class FakeWindowAttention implements WindowAttention {
  FakeWindowAttention(this.log);

  final List<String> log;

  @override
  Future<void> request() async => log.add('ask attention');

  @override
  Future<void> clear() async => log.add('clear attention');

  @override
  Future<void> present(String? activationToken) async =>
      log.add('present $activationToken');
}

/// The panel of a ringing call on macOS, which tests press the buttons of.
class FakeCallPanel implements CallPanel {
  FakeCallPanel(this.log);

  final List<String> log;

  @override
  CallNotificationHandlers? callHandlers;

  /// What the panel shows, `null` while it is not up.
  CallPanelContent? shown;

  @override
  Future<void> show(CallPanelContent content) async {
    log.add('panel ${content.call.callId}');
    shown = content;
  }

  @override
  Future<void> close() async {
    log.add('close panel');
    shown = null;
  }
}

/// The calls ringing for the accounts that run, which tests set, each
/// account with a directory of its own.
class FakeAccountsRinging extends ChangeNotifier implements AccountsRinging {
  FakeAccountsRinging(this.log);

  final List<String> log;
  final directories = <String, FakeDirectory>{};
  final _ringing = <String, List<IncomingCall>>{};
  var disposed = false;

  @override
  Map<String, List<IncomingCall>> get ringing => Map.unmodifiable(_ringing);

  void ring(String accountId, List<IncomingCall> calls) {
    _ringing[accountId] = calls;
    notifyListeners();
  }

  @override
  FakeDirectory directory(String accountId) =>
      directories.putIfAbsent(accountId, () => FakeDirectory(log));

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

/// Fake alert outlets, logging into one list.
class AlertHarness {
  /// [ringsForCalls] as the desktop's notifications of calls, as on Windows.
  AlertHarness({this.ringsForCalls = false});

  final bool ringsForCalls;
  final log = <String>[];
  late final notifications = FakeCallNotifications(
    log,
    ringsForCalls: ringsForCalls,
  );
  late final ringtone = FakeRingtone(log);
  late final attention = FakeWindowAttention(log);
  late final panel = FakeCallPanel(log);

  /// Without a panel, as on the desktops other than macOS.
  late final outlets = CallAlertOutlets(
    notifications: notifications,
    ringtone: ringtone,
    attention: attention,
  );

  /// With the panel, as on macOS.
  late final outletsWithPanel = CallAlertOutlets(
    notifications: notifications,
    ringtone: ringtone,
    attention: attention,
    panel: panel,
  );
}
