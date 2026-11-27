import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:meteor/services/push/push_provider.dart';
import 'package:meteor/services/push/unified_push/push_gateway_choice.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

/// Where a UnifiedPush registration stands, for the settings to show.
enum UnifiedPushPhase {
  /// Looking for distributors.
  starting,

  /// The platform's side of UnifiedPush can't be reached, such as the
  /// session bus.
  unavailable,

  /// No distributor is installed.
  noDistributor,

  /// There are distributors and the user has yet to choose one.
  chooseDistributor,

  /// Waiting for the chosen distributor's endpoint.
  registering,

  /// The distributor gave an endpoint.
  registered,

  /// The registration did not go through, see
  /// [UnifiedPushState.failureReason].
  failed,
}

@immutable
class UnifiedPushState {
  const UnifiedPushState({
    required this.phase,
    this.distributors = const [],
    this.distributor,
    this.failureReason,
    this.ended = false,
  });

  final UnifiedPushPhase phase;
  final List<UnifiedPushDistributor> distributors;

  /// The id of the chosen distributor.
  final String? distributor;

  /// Why the registration failed, when [phase] is [UnifiedPushPhase.failed]:
  /// the distributor's reason, such as `NETWORK`, or one of
  /// [UnifiedPushRegistrationFailed]'s own.
  final String? failureReason;

  /// The distributor ended the registration, or went, so a distributor has
  /// to be chosen again.
  final bool ended;

  UnifiedPushState copyWith({
    UnifiedPushPhase? phase,
    List<UnifiedPushDistributor>? distributors,
    String? failureReason,
  }) => UnifiedPushState(
    phase: phase ?? this.phase,
    distributors: distributors ?? this.distributors,
    distributor: distributor,
    failureReason: failureReason,
    ended: ended,
  );
}

/// UnifiedPush as a [PushProvider]: registers with the distributor the user
/// chose, or the only one there is, and gives its endpoint with the Matrix
/// gateway [PushGatewayChoice] picks for it. Pushes while the app runs are
/// left to sync; those while it does not run go to the platform's background
/// handler, on Linux the helper `meteor-unifiedpush`.
///
/// What the distributor says and what [PushManager] asks are taken one after
/// another, so that an endpoint is only given once its gateway is known and
/// while it still is the registration's.
///
/// A registration the distributor ended, or one whose distributor went, is
/// not made again until the user chooses a distributor, whether the app
/// heard of it while running or finds it on starting: the user may have
/// removed Meteor in the distributor on purpose.
class UnifiedPushProvider implements PushProvider {
  UnifiedPushProvider({
    required this._connector,
    required this._gateways,
    this._beforeStart,
  });

  /// The same as FCM's, as the pusher's key tells the two apart.
  static const appId = 'cc.lxy.meteor';

  /// The provider in use, for the settings to show and to choose through.
  static final ValueNotifier<UnifiedPushProvider?> running = ValueNotifier(
    null,
  );

  final UnifiedPushConnector _connector;
  final PushGatewayChoice _gateways;
  final Future<void> Function()? _beforeStart;
  final StreamController<PushEndpoint> _endpointChanges =
      StreamController.broadcast();
  final StreamController<void> _endpointLosses = StreamController.broadcast();
  final ValueNotifier<UnifiedPushState> _state = ValueNotifier(
    const UnifiedPushState(phase: UnifiedPushPhase.starting),
  );
  StreamSubscription<UnifiedPushEvent>? _events;
  bool _started = false;

  /// Whether the distributors were looked at and the registration set going
  /// since the last start; not after the platform could not be reached.
  bool _settled = false;
  Future<void> _turns = Future.value();

  /// The endpoint last given out, so that a distributor confirming it on
  /// every start does not register the pusher again each time.
  String? _given;

  ValueListenable<UnifiedPushState> get state => _state;

  /// Completes once everything taken in so far is done with.
  @visibleForTesting
  Future<void> get idle => _inTurn(() async {});

  /// Runs [work] after everything before it.
  Future<T> _inTurn<T>(Future<T> Function() work) {
    final result = _turns.then((_) => work());
    _turns = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  @override
  Future<void> start() async {
    if (!_started) {
      _started = true;
      await _beforeStart?.call();
      _events = _connector.events.listen(
        (event) => unawaited(_inTurn(() => _handle(event))),
      );
      running.value = this;
    }
    if (!_settled) {
      await _inTurn(_settle);
    }
  }

  Future<void> _settle() async {
    try {
      final distributors = await _connector.distributors();
      final chosen = await _connector.distributor();
      final ended = await _connector.registrationEnded();
      if (await _connector.endpoint() == null) {
        // The registration may have ended while the app was not running.
        _given = null;
        _endpointLosses.add(null);
      }
      _settled = true;
      if (chosen != null) {
        await _register(chosen, distributors);
      } else if (!ended && distributors.length == 1) {
        await _register(distributors.single.id, distributors);
      } else {
        _state.value = _choosing(distributors, ended: ended);
      }
    } on UnifiedPushUnavailable catch (error) {
      debugPrint('UnifiedPushProvider: $error');
      _state.value = const UnifiedPushState(
        phase: UnifiedPushPhase.unavailable,
      );
    }
  }

  static UnifiedPushState _choosing(
    List<UnifiedPushDistributor> distributors, {
    required bool ended,
  }) => UnifiedPushState(
    phase: distributors.isEmpty
        ? UnifiedPushPhase.noDistributor
        : UnifiedPushPhase.chooseDistributor,
    distributors: distributors,
    ended: ended,
  );

  /// Registers with [distributor] in place of the one chosen before, whose
  /// endpoint is void from now on.
  Future<void> choose(String distributor) => _inTurn(() async {
    try {
      if (await _connector.distributor() case final chosen?
          when chosen != distributor) {
        _given = null;
        _endpointLosses.add(null);
      }
      await _register(distributor, _state.value.distributors);
    } on UnifiedPushUnavailable catch (error) {
      debugPrint('UnifiedPushProvider: $error');
      _state.value = const UnifiedPushState(
        phase: UnifiedPushPhase.unavailable,
      );
    }
  });

  /// Looks again at which distributors are installed, as one may have come or
  /// gone while the app ran, and tries again what the platform did not let
  /// happen before.
  Future<void> refresh() => _inTurn(() async {
    if (!_settled) {
      await _settle();
      return;
    }
    try {
      final distributors = await _connector.distributors();
      final current = _state.value;
      if (current.distributor == null &&
          !current.ended &&
          distributors.length == 1) {
        await _register(distributors.single.id, distributors);
        return;
      }
      _state.value = current.distributor == null
          ? _choosing(distributors, ended: current.ended)
          : current.copyWith(
              distributors: distributors,
              failureReason: current.failureReason,
            );
    } on UnifiedPushUnavailable catch (error) {
      debugPrint('UnifiedPushProvider: $error');
      _settled = false;
      _state.value = const UnifiedPushState(
        phase: UnifiedPushPhase.unavailable,
      );
    }
  });

  Future<void> _register(
    String distributor,
    List<UnifiedPushDistributor> distributors,
  ) async {
    _state.value = UnifiedPushState(
      phase: UnifiedPushPhase.registering,
      distributors: distributors,
      distributor: distributor,
    );
    await _connector.register(distributor);
  }

  @override
  Future<PushMessage?> takeLaunchPush() async => null;

  /// `null` until the distributor gave an endpoint; it then comes through
  /// [endpointChanges]. After [invalidateEndpoint] this registers again with
  /// the distributor chosen before.
  @override
  Future<PushEndpoint?> currentEndpoint() => _inTurn(() async {
    try {
      final endpoint = await _connector.endpoint();
      if (endpoint == null) {
        final chosen = await _connector.distributor();
        if (chosen != null &&
            _settled &&
            _state.value.phase != UnifiedPushPhase.registering) {
          await _register(chosen, _state.value.distributors);
        }
        return null;
      }
      return await _give(endpoint);
    } on UnifiedPushUnavailable catch (error) {
      debugPrint('UnifiedPushProvider: $error');
      return null;
    }
  });

  /// [endpoint] with its gateway, unless it stopped being the registration's
  /// while the gateway was looked for.
  Future<PushEndpoint?> _give(String endpoint) async {
    final gateway = await _gateways.gatewayFor(endpoint);
    if (await _connector.endpoint() != endpoint) {
      return null;
    }
    _given = endpoint;
    _state.value = _state.value.copyWith(phase: UnifiedPushPhase.registered);
    return PushEndpoint(pushkey: endpoint, appId: appId, gatewayUrl: gateway);
  }

  Future<void> _handle(UnifiedPushEvent event) async {
    switch (event) {
      case UnifiedPushNewEndpoint(:final endpoint):
        if (endpoint == _given) {
          _state.value = _state.value.copyWith(
            phase: UnifiedPushPhase.registered,
          );
          return;
        }
        if (await _give(endpoint) case final given?) {
          _endpointChanges.add(given);
        }
      case UnifiedPushUnregistered():
        _given = null;
        _endpointLosses.add(null);
        try {
          _state.value = _choosing(
            await _connector.distributors(),
            ended: true,
          );
        } on UnifiedPushUnavailable catch (error) {
          debugPrint('UnifiedPushProvider: $error');
          _settled = false;
          _state.value = const UnifiedPushState(
            phase: UnifiedPushPhase.unavailable,
          );
        }
      case UnifiedPushRegistrationFailed(:final reason):
        _state.value = _state.value.copyWith(
          phase: UnifiedPushPhase.failed,
          failureReason: reason,
        );
      case UnifiedPushDistributorBack():
        if (_state.value.distributor case final chosen?) {
          await _register(chosen, _state.value.distributors);
        }
      case UnifiedPushMessage():
        // The app is running, so sync tells of the event already.
        break;
    }
  }

  @override
  Stream<PushEndpoint> get endpointChanges => _endpointChanges.stream;

  @override
  Stream<void> get endpointLosses => _endpointLosses.stream;

  @override
  Stream<PushMessage> get openedPushes => const Stream.empty();

  @override
  Future<void> invalidateEndpoint() => _inTurn(() async {
    _given = null;
    try {
      await _connector.unregister();
    } on UnifiedPushUnavailable catch (error) {
      debugPrint('UnifiedPushProvider: $error');
    }
  });

  @override
  Future<void> stop() async {
    _started = false;
    _settled = false;
    await _events?.cancel();
    _events = null;
    if (running.value == this) {
      running.value = null;
    }
    // Not in turn: a turn may be waiting on the bus, which closing ends.
    await _connector.close();
  }
}

UnifiedPushConnector? _connector;

/// The platform's connector, one for the process: on Linux it owns a bus
/// name, which a second one could not.
UnifiedPushConnector? unifiedPushConnector(String dataDir) {
  if (kIsWeb) {
    return null;
  }
  if (Platform.isAndroid) {
    return _connector ??= AndroidUnifiedPushConnector();
  }
  if (Platform.isLinux) {
    return _connector ??= LinuxUnifiedPushConnector(
      serviceName: linuxUnifiedPushServiceName,
      stateFile: File('$dataDir${Platform.pathSeparator}unifiedpush.json'),
    );
  }
  return null;
}

/// The name distributors call the app by on the session bus. Flatpak lets an
/// app own names under its id without asking.
const linuxUnifiedPushServiceName = 'cc.lxy.meteor.UnifiedPush';
