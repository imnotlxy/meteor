import 'package:meteor/services/push/push_provider.dart';

/// No push transport: nothing is registered with the homeserver and
/// notifications only appear while the app process is alive.
class DisabledPushProvider implements PushProvider {
  @override
  PushProviderKind get kind => PushProviderKind.disabled;

  @override
  Future<void> start() async {}

  @override
  Future<String?> takeLaunchRoomId() async => null;

  @override
  Future<PushEndpoint?> currentEndpoint() async => null;

  @override
  Stream<PushEndpoint> get endpointChanges => const Stream.empty();

  @override
  Stream<String> get openedRoomIds => const Stream.empty();

  @override
  Future<void> invalidateEndpoint() async {}

  @override
  Future<void> stop() async {}
}
