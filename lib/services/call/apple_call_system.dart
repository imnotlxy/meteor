// iOS has no system the app reports its calls to, as the app does not use
// CallKit: LiveKit keeps the audio session of a call. What the phone lets
// the call play at still comes from that session, and so does where it
// plays, whatever changed it: the user here, a headset put on or taken off.
//
// LiveKit's only way to leave the session as it is told is experimental.
// ignore_for_file: experimental_member_use
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:livekit_client/livekit_client.dart' as livekit;

import 'call_system.dart';

/// The audio session's side: which routes there are, and choosing one.
abstract interface class AppleAudioSession {
  /// What a session before this one left behind is undone: Dart starts
  /// anew on a hot restart, and what it asked for here does not.
  Future<void> reset();

  /// Makes the session one that plays and records, at the ear, until
  /// [letGo]. Left to LiveKit it only plays while the call captures
  /// nothing, the microphone denied or muted, and a session that only
  /// plays has no earpiece.
  Future<void> hold();

  /// Completes once the call's audio neither plays nor captures.
  Future<void> whenSilent();

  /// Gives the session of a silent call back to LiveKit.
  Future<void> letGo();

  /// Tells of the routes from now on, and whenever they change.
  Future<void> watch(void Function(List<TelecomRoute>, String? current) told);

  Future<void> unwatch();

  /// Plays at the speaker ([aloud]), over a headset too when [evenWorn];
  /// otherwise at the ear, or the headset the user wears.
  Future<void> setAloud(bool aloud, {bool evenWorn = false});

  /// Plays at the route of [id], one of those not the speaker.
  Future<void> select(String id);
}

/// The session over LiveKit's audio manager, which activates it, and the
/// app's own channel for the routes.
class PlatformAppleAudioSession implements AppleAudioSession {
  static const _channel = MethodChannel('cc.lxy.meteor/call_audio');

  /// LiveKit activates the session once for every configuration it
  /// applies, and deactivates it once. So it applies this one alone for a
  /// call, and where the call plays changes on the session itself.
  static const _playAndRecord = livekit.AudioSessionOptions.communication(
    apple: livekit.AppleAudioSessionConfiguration(
      category: livekit.AppleAudioCategory.playAndRecord,
      categoryOptions: {
        livekit.AppleAudioCategoryOption.allowBluetooth,
        livekit.AppleAudioCategoryOption.allowBluetoothA2DP,
        livekit.AppleAudioCategoryOption.allowAirPlay,
      },
      mode: livekit.AppleAudioMode.voiceChat,
    ),
  );

  livekit.AudioManager get _manager => livekit.AudioManager.instance;

  @override
  Future<void> reset() async {
    _channel.setMethodCallHandler(null);
    await _channel.invokeMethod<void>('stop');
    await _manager.setAudioSessionManagementMode(
      livekit.AudioSessionManagementMode.automatic,
    );
  }

  @override
  Future<void> hold() => _manager.setAudioSessionOptions(_playAndRecord);

  @override
  Future<void> whenSilent() async {
    bool silent(livekit.AudioEngineState state) =>
        !state.isPlayoutEnabled && !state.isRecordingEnabled;
    if (silent(_manager.audioEngineState)) return;
    await _manager.audioEngineStateStream.firstWhere(silent);
  }

  @override
  Future<void> letGo() async {
    await _manager.deactivateAudioSession();
    await _manager.setAudioSessionManagementMode(
      livekit.AudioSessionManagementMode.automatic,
    );
  }

  @override
  Future<void> watch(
    void Function(List<TelecomRoute>, String? current) told,
  ) async {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'routes') return;
      final arguments = call.arguments as Map;
      told([
        for (final route in arguments['routes'] as List)
          TelecomRoute.fromMap(route as Map),
      ], arguments['current'] as String?);
    });
    await _channel.invokeMethod<void>('start');
  }

  @override
  Future<void> unwatch() async {
    _channel.setMethodCallHandler(null);
    await _channel.invokeMethod<void>('stop');
  }

  @override
  Future<void> setAloud(bool aloud, {bool evenWorn = false}) => _asked(
    _channel.invokeMethod<void>('aloud', {
      'aloud': aloud,
      'evenWorn': evenWorn,
    }),
  );

  @override
  Future<void> select(String id) =>
      _asked(_channel.invokeMethod<void>('select', {'id': id}));

  Future<void> _asked(Future<void> answer) async {
    try {
      await answer;
    } on PlatformException catch (error) {
      throw appleRouteErrorOf(error.code) ?? error;
    }
  }
}

/// What the session's answer of [code] to a route asked for means.
@visibleForTesting
Exception? appleRouteErrorOf(String code) => switch (code) {
  'route_gone' => const CallRouteGone(),
  'session_failed' => const CallRouteRefused(),
  _ => null,
};

/// A phone's or tablet's routes for the one call the app is in, told as
/// the [CallSystem] that Android's Telecom is.
class AppleCallSystem extends NoCallSystem {
  AppleCallSystem([AppleAudioSession? session])
    : _session = session ?? PlatformAppleAudioSession() {
    _inTurn(_session.reset).ignore();
  }

  final AppleAudioSession _session;
  final _actions = StreamController<TelecomAction>.broadcast();
  TelecomCall? _call;
  var _routes = const <TelecomRoute>[];

  /// Counts the calls begun and ended, so that what was started for a call
  /// stops at the first step that finds another, or none, in its place.
  var _turn = 0;
  Future<void> _steps = Future.value();
  var _held = false;

  /// One step with the session at a time, in the order asked for.
  Future<T> _inTurn<T>(Future<T> Function() step) {
    final done = _steps.then((_) => step());
    _steps = done.then<void>((_) {}, onError: (_) {});
    return done;
  }

  @override
  Future<bool> dial(TelecomCall call) => _begin(call);

  @override
  Future<bool> answer(TelecomCall call) => _begin(call);

  Future<bool> _begin(TelecomCall call) {
    final turn = ++_turn;
    _call = call;
    _routes = const [];
    return _inTurn(() async {
      if (turn != _turn) return false;
      if (_held) {
        // Never aloud before the call center chose to: the session is
        // still as the call before left it.
        await _session.setAloud(false);
      } else {
        await _session.hold();
        _held = true;
      }
      // Ended meanwhile, and what ends it comes after this.
      if (turn != _turn) return false;
      await _session.watch((routes, current) {
        if (turn != _turn) return;
        _routes = routes;
        _actions.add(
          TelecomRoutes(
            call.accountId,
            call.roomId,
            routes: routes,
            current: current,
          ),
        );
      });
      return true;
    });
  }

  @override
  Future<void> route(String? accountId, String roomId, String routeId) async {
    if (_call?.roomId != roomId) return;
    final route = _routes.where((route) => route.id == routeId).firstOrNull;
    if (route == null) throw const CallRouteGone();
    if (route.kind == TelecomRouteKind.speaker) {
      // Only a headset has to be overridden, and an override would keep
      // the sound from one put on later.
      await _session.setAloud(true, evenWorn: _routes.any(_isWorn));
    } else {
      await _session.setAloud(false);
      await _session.select(route.id);
    }
  }

  static bool _isWorn(TelecomRoute route) =>
      route.kind == TelecomRouteKind.bluetooth ||
      route.kind == TelecomRouteKind.wiredHeadset;

  @override
  Future<void> end(String? accountId, String roomId, TelecomEnd end) async {
    if (_call?.roomId != roomId) return;
    _call = null;
    final turn = ++_turn;
    await _inTurn(_session.unwatch);
    // The call still plays as it is left, and the session cannot be given
    // back under it. A call begun meanwhile keeps it.
    await _session.whenSilent();
    await _inTurn(() async {
      if (turn != _turn || !_held) return;
      await _session.letGo();
      _held = false;
    });
  }

  @override
  Stream<TelecomAction> get actions => _actions.stream;
}
