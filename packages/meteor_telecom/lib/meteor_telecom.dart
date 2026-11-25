/// Android's Telecom, its phone call foreground service and the call
/// notifications, for the calls of every engine of the app's process.
library;

import 'dart:async';

import 'dart:ui';

import 'package:flutter/services.dart';

/// Why a call ends, which Telecom tells as a `DisconnectCause`. Mirrors
/// `CallEnd` in `CallPolicies.kt`.
enum TelecomEnd {
  local('LOCAL'),
  remote('REMOTE'),
  canceled('CANCELED'),
  missed('MISSED'),
  rejected('REJECTED'),
  answeredElsewhere('ANSWERED_ELSEWHERE'),
  error('ERROR'),
  other('OTHER');

  const TelecomEnd(this.wire);

  final String wire;
}

/// A call as the system shows it.
class TelecomCall {
  const TelecomCall({
    required this.roomId,
    required this.accountId,
    required this.name,
    this.eventId,
    this.callerId,
    this.video = false,
    this.expiresAt,
    this.avatarPath,
  });

  final String roomId;
  final String? accountId;

  /// Who or what the call is with, as the notification and the car name it.
  final String name;

  /// The notification that rang, for a ringing call.
  final String? eventId;
  final String? callerId;
  final bool video;

  /// When the ring stops by itself, from Rust's rules.
  final DateTime? expiresAt;
  final String? avatarPath;

  Map<String, Object?> toMap() => {
    'roomId': roomId,
    'accountId': accountId,
    'name': name,
    'eventId': eventId,
    'callerId': callerId,
    'video': video,
    'expiresAtMillis': expiresAt?.millisecondsSinceEpoch,
    'avatarPath': avatarPath,
  };

  static TelecomCall? fromMap(Object? map) {
    if (map is! Map) return null;
    final roomId = map['roomId'];
    if (roomId is! String) return null;
    final expiresAt = map['expiresAtMillis'];
    return TelecomCall(
      roomId: roomId,
      accountId: map['accountId'] as String?,
      name: map['name'] as String? ?? roomId,
      eventId: map['eventId'] as String?,
      callerId: map['callerId'] as String?,
      video: map['video'] == true,
      expiresAt: expiresAt is int
          ? DateTime.fromMillisecondsSinceEpoch(expiresAt)
          : null,
    );
  }
}

/// The words of the call notifications.
class TelecomLabels {
  const TelecomLabels({
    required this.ringingChannel,
    required this.ongoingChannel,
    required this.incoming,
    required this.ongoing,
    required this.ongoingVideo,
    required this.dialing,
    required this.answer,
    required this.decline,
    required this.hangUp,
    required this.sharing,
    required this.stopSharing,
  });

  final String ringingChannel;
  final String ongoingChannel;
  final String incoming;

  /// What the notification of a call this device is in says, without and
  /// with video: the system picks as the call's video comes and goes.
  final String ongoing;
  final String ongoingVideo;
  final String dialing;
  final String answer;
  final String decline;
  final String hangUp;

  /// What the notification of a call says while it shares the screen.
  final String sharing;
  final String stopSharing;

  Map<String, String> toMap() => {
    'ringingChannel': ringingChannel,
    'ongoingChannel': ongoingChannel,
    'incoming': incoming,
    'ongoing': ongoing,
    'ongoingVideo': ongoingVideo,
    'dialing': dialing,
    'answer': answer,
    'decline': decline,
    'hangUp': hangUp,
    'sharing': sharing,
    'stopSharing': stopSharing,
  };
}

enum TelecomRouteKind {
  earpiece,
  speaker,
  bluetooth,
  wiredHeadset,
  streaming,
  unknown,
}

/// Somewhere the call's audio can play, as Telecom lists it.
class TelecomRoute {
  const TelecomRoute({
    required this.id,
    required this.name,
    required this.kind,
  });

  /// A route as the platform's side of a channel sends it.
  factory TelecomRoute.fromMap(Map<Object?, Object?> route) => TelecomRoute(
    id: route['id'] as String,
    name: route['name'] as String? ?? '',
    kind: TelecomRouteKind.values.firstWhere(
      (kind) => kind.name == route['kind'],
      orElse: () => TelecomRouteKind.unknown,
    ),
  );

  final String id;
  final String name;
  final TelecomRouteKind kind;

  @override
  bool operator ==(Object other) =>
      other is TelecomRoute &&
      other.id == id &&
      other.name == name &&
      other.kind == kind;

  @override
  int get hashCode => Object.hash(id, name, kind);
}

/// What the user did to a call outside the app's screens, or what Telecom
/// tells of it.
sealed class TelecomAction {
  const TelecomAction(this.accountId, this.roomId);

  /// Whose call it is: two accounts of the device may be in one room.
  final String? accountId;
  final String roomId;
}

/// The user answered from the notification; [call] waits in the plugin for
/// the account's app to take it.
class TelecomAnswerPending extends TelecomAction {
  TelecomAnswerPending(this.call) : super(call.accountId, call.roomId);

  final TelecomCall call;
}

class TelecomDecline extends TelecomAction {
  TelecomDecline(this.call) : super(call.accountId, call.roomId);

  final TelecomCall call;
}

class TelecomHangUp extends TelecomAction {
  const TelecomHangUp(super.accountId, super.roomId);
}

class TelecomMute extends TelecomAction {
  const TelecomMute(super.accountId, super.roomId, {required this.muted});

  final bool muted;
}

class TelecomRoutes extends TelecomAction {
  const TelecomRoutes(
    super.accountId,
    super.roomId, {
    required this.routes,
    this.current,
  });

  final List<TelecomRoute> routes;
  final String? current;
}

/// A ring the system has, which rings on while this holds it: until the one
/// who rang it says why the ring stopped, or lets go of it. Each engine
/// that rings a call holds it, and the call stops ringing once nobody does.
class TelecomRing {
  const TelecomRing(this.call, this.claim, {required this.isNew});

  final TelecomCall call;

  /// Which of this engine's holds it is.
  final int claim;

  /// Whether the call rang anew, rather than a ring the process has.
  final bool isNew;
}

/// The `cc.lxy.meteor/telecom` channel of this engine.
class MeteorTelecom {
  MeteorTelecom._() {
    _channel.setMethodCallHandler(_handle);
  }

  static final instance = MeteorTelecom._();

  static const _channel = MethodChannel('cc.lxy.meteor/telecom');

  final _actions = StreamController<TelecomAction>.broadcast();

  Stream<TelecomAction> get actions => _actions.stream;

  final _screenSharesEnded = StreamController<int>.broadcast();

  /// The shares of [startScreenShare] that ended outside the app's screens:
  /// the system stopped capturing, or the user did, there or from the
  /// call's notification. Nothing is left to stop for them here.
  Stream<int> get screenSharesEnded => _screenSharesEnded.stream;

  final _screenConsentsOver = StreamController<int>.broadcast();

  /// The shares of [startScreenConsent] whose question is over: answered
  /// before this tells of it, or never put, or lost with the screen it was
  /// on, and no answer comes then.
  Stream<int> get screenConsentsOver => _screenConsentsOver.stream;

  var _claims = 0;

  /// Rings [call], or holds the ring the process has of it.
  Future<TelecomRing> ring(TelecomCall call, TelecomLabels labels) async {
    final claim = ++_claims;
    final isNew = await _channel.invokeMethod<bool>('ring', {
      ..._with(call, labels),
      'claim': claim,
    });
    return TelecomRing(call, claim, isNew: isNew ?? false);
  }

  /// Whether Telecom took the call, and with it the call's audio.
  Future<bool> dial(TelecomCall call, TelecomLabels labels) async =>
      await _channel.invokeMethod<bool>('dial', _with(call, labels)) ?? false;

  /// Whether Telecom has the call, and with it the call's audio.
  Future<bool> answer(TelecomCall call, TelecomLabels labels) async =>
      await _channel.invokeMethod<bool>('answer', _with(call, labels)) ?? false;

  Future<void> activate(String? accountId, String roomId) =>
      _channel.invokeMethod('activate', _key(accountId, roomId));

  Future<void> setVideo(String? accountId, String roomId, bool video) =>
      _channel.invokeMethod('setVideo', {
        ..._key(accountId, roomId),
        'video': video,
      });

  /// Has the service take up what the user may have let the app capture
  /// since, which Android adds only when asked.
  Future<void> permissionsChanged() =>
      _channel.invokeMethod('permissionsChanged');

  Future<void> route(String? accountId, String roomId, String routeId) =>
      _channel.invokeMethod('route', {
        ..._key(accountId, roomId),
        'routeId': routeId,
      });

  Future<void> end(String? accountId, String roomId, TelecomEnd end) => _channel
      .invokeMethod('end', {..._key(accountId, roomId), 'end': end.wire});

  /// Ends [ring]'s call if it still rings for that notification, not after
  /// the user answered it here.
  Future<void> ringStopped(TelecomRing ring, TelecomEnd end) =>
      _channel.invokeMethod('ringStopped', {..._ofRing(ring), 'end': end.wire});

  /// No longer holds [ring], which ends it if nobody else does.
  Future<void> release(TelecomRing ring) =>
      _channel.invokeMethod('release', _ofRing(ring));

  /// Whether the app's screen is where the user can be asked now if the
  /// screen may be captured for [share], a number of the caller's choosing.
  /// WebRTC, which asks, neither asks nor answers when it is not, nor
  /// answers when the screen goes away; [screenConsentsOver] tells then.
  Future<bool> startScreenConsent(int share) async =>
      await _channel.invokeMethod<bool>('startScreenConsent', share) ?? false;

  /// Has the call's foreground service hold the screen for [share], the
  /// number of the caller's choosing, once the user agreed to the capture
  /// and before it starts. Returns whether it does: Android lets nothing
  /// capture the screen otherwise. The call's notification then tells of the
  /// share and can stop it.
  Future<bool> startScreenShare(int share) async =>
      await _channel.invokeMethod<bool>('startScreenShare', share) ?? false;

  /// The capture for [share] stopped, or never started.
  Future<void> stopScreenShare(int share) =>
      _channel.invokeMethod('stopScreenShare', share);

  Future<TelecomCall?> pendingAnswer() async =>
      TelecomCall.fromMap(await _channel.invokeMethod<Object>('pendingAnswer'));

  /// The app gave up on the answer [pendingAnswer] told of, for the call
  /// of [accountId] in [roomId].
  Future<void> abandonAnswer(String? accountId, String roomId) =>
      _channel.invokeMethod('abandonAnswer', _key(accountId, roomId));

  /// Names the function that takes the user's declines to the server when
  /// the process that rang the call is gone. It runs in an engine of its
  /// own and calls [takeDeclines] until they are done.
  Future<void> setDeclineHandler(void Function() handler) async {
    final handle = PluginUtilities.getCallbackHandle(handler);
    if (handle == null) return;
    await _channel.invokeMethod('setDeclineHandler', {
      'handle': handle.toRawHandle(),
    });
  }

  /// Takes the declines the decline handler is there for, until none are
  /// left.
  Future<List<TelecomCall>> takeDeclines() async {
    final taken = <TelecomCall>[];
    do {
      final declines = await _channel.invokeMethod<List<Object?>>(
        'takeDeclines',
      );
      for (final decline in declines ?? const []) {
        final call = TelecomCall.fromMap(decline);
        if (call != null) taken.add(call);
      }
      if (taken.isNotEmpty) return taken;
    } while (!(await _channel.invokeMethod<bool>('declinesTaken') ?? true));
    return taken;
  }

  Future<bool> canUseFullScreenIntent() async =>
      await _channel.invokeMethod<bool>('canUseFullScreenIntent') ?? true;

  Future<bool> openFullScreenIntentSettings() async =>
      await _channel.invokeMethod<bool>('openFullScreenIntentSettings') ??
      false;

  Map<String, Object?> _key(String? accountId, String roomId) => {
    'accountId': accountId,
    'roomId': roomId,
  };

  Map<String, Object?> _ofRing(TelecomRing ring) => {
    ..._key(ring.call.accountId, ring.call.roomId),
    'eventId': ring.call.eventId,
    'claim': ring.claim,
  };

  Map<String, Object?> _with(TelecomCall call, TelecomLabels labels) => {
    ...call.toMap(),
    'labels': labels.toMap(),
  };

  Future<void> _handle(MethodCall call) async {
    final arguments = call.arguments;
    if (call.method == 'screenShareEnded' && arguments is int) {
      _screenSharesEnded.add(arguments);
      return;
    }
    if (call.method == 'screenConsentOver' && arguments is int) {
      _screenConsentsOver.add(arguments);
      return;
    }
    final action = switch (call.method) {
      'answerPending' => switch (TelecomCall.fromMap(arguments)) {
        final TelecomCall call => TelecomAnswerPending(call),
        null => null,
      },
      'decline' => switch (TelecomCall.fromMap(arguments)) {
        final TelecomCall call => TelecomDecline(call),
        null => null,
      },
      'hangUp' when arguments is Map => TelecomHangUp(
        arguments['accountId'] as String?,
        arguments['roomId'] as String,
      ),
      'mute' when arguments is Map => TelecomMute(
        arguments['accountId'] as String?,
        arguments['roomId'] as String,
        muted: arguments['muted'] == true,
      ),
      'routes' when arguments is Map => TelecomRoutes(
        arguments['accountId'] as String?,
        arguments['roomId'] as String,
        routes: [
          for (final route in arguments['routes'] as List? ?? const [])
            if (route is Map) TelecomRoute.fromMap(route),
        ],
        current: arguments['current'] as String?,
      ),
      _ => null,
    };
    if (action != null) _actions.add(action);
  }
}
