import 'dart:async';

import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

/// A distributor's side as the provider sees it, answering registrations
/// with [endpointOnRegister].
class FakeUnifiedPushConnector implements UnifiedPushConnector {
  FakeUnifiedPushConnector(
    this.installed, {
    this.chosen,
    this.registeredEndpoint,
  });

  List<UnifiedPushDistributor> installed;
  String? chosen;
  String? registeredEndpoint;
  bool ended = false;

  /// Thrown by every call, as by a connector without a session bus.
  Object? unavailable;
  String? endpointOnRegister = 'http://127.0.0.1:9/up/first';
  final List<String> calls = [];
  final StreamController<UnifiedPushEvent> _events = StreamController.broadcast(
    sync: true,
  );

  void emit(UnifiedPushEvent event) => _events.add(event);

  @override
  Future<List<UnifiedPushDistributor>> distributors() async {
    if (unavailable case final cause?) {
      throw UnifiedPushUnavailable(cause);
    }
    return installed;
  }

  @override
  Future<String?> distributor() async => chosen;

  @override
  Future<bool> registrationEnded() async => ended;

  @override
  Future<void> close() async => calls.add('close');

  @override
  Future<String?> endpoint() async => registeredEndpoint;

  @override
  Future<void> register(String distributor) async {
    calls.add('register $distributor');
    chosen = distributor;
    ended = false;
    final endpoint = endpointOnRegister;
    if (endpoint != null && registeredEndpoint == null) {
      registeredEndpoint = endpoint;
      // As a distributor answers: after the registration is asked for.
      scheduleMicrotask(() => _events.add(UnifiedPushNewEndpoint(endpoint)));
    }
  }

  @override
  Future<void> unregister() async {
    calls.add('unregister');
    registeredEndpoint = null;
  }

  @override
  Stream<UnifiedPushEvent> get events => _events.stream;
}
