import 'dart:typed_data';

import 'package:meta/meta.dart';

/// An app on the device that delivers UnifiedPush messages.
@immutable
class UnifiedPushDistributor {
  const UnifiedPushDistributor({required this.id, required this.name});

  /// The package name on Android, the D-Bus name on Linux.
  final String id;

  /// What the user knows it by.
  final String name;

  @override
  bool operator ==(Object other) =>
      other is UnifiedPushDistributor && other.id == id && other.name == name;

  @override
  int get hashCode => Object.hash(id, name);
}

/// What a distributor tells the app.
@immutable
sealed class UnifiedPushEvent {
  const UnifiedPushEvent();
}

/// The registration has an endpoint, new or the one it had.
final class UnifiedPushNewEndpoint extends UnifiedPushEvent {
  const UnifiedPushNewEndpoint(this.endpoint);

  final String endpoint;
}

/// The registration is gone: the distributor ended it, or was removed.
final class UnifiedPushUnregistered extends UnifiedPushEvent {
  const UnifiedPushUnregistered();
}

/// The app could not be registered. [reason] is the spec's, such as
/// `NETWORK` or `ACTION_REQUIRED`, where the distributor gave one, or one of
/// the connector's own: [unreachable], [nameTaken].
final class UnifiedPushRegistrationFailed extends UnifiedPushEvent {
  const UnifiedPushRegistrationFailed(this.reason);

  /// The distributor is not running, nor can the bus start it.
  static const unreachable = 'UNREACHABLE';

  /// Another process holds the app's name on the bus, which distributors
  /// would hand the registration to.
  static const nameTaken = 'NAME_TAKEN';

  final String? reason;
}

/// The platform's side of UnifiedPush can't be reached, such as without a
/// session bus.
class UnifiedPushUnavailable implements Exception {
  const UnifiedPushUnavailable(this.cause);

  final Object cause;

  @override
  String toString() => 'UnifiedPushUnavailable: $cause';
}

/// The chosen distributor is on the bus again after a registration that could
/// not reach it, so registering can go on.
final class UnifiedPushDistributorBack extends UnifiedPushEvent {
  const UnifiedPushDistributorBack();
}

/// A push, as the application server sent it.
final class UnifiedPushMessage extends UnifiedPushEvent {
  const UnifiedPushMessage(this.content);

  final Uint8List content;
}

/// The app's side of UnifiedPush on one platform. It holds one registration,
/// for the distributor the user chose, and keeps that choice when the app
/// unregisters, so that registering again needs no new choice. When the
/// distributor ends the registration, or is removed, the choice goes, and
/// [registrationEnded] says so until the user chooses again. Its calls throw
/// [UnifiedPushUnavailable] where the platform can't be reached.
abstract interface class UnifiedPushConnector {
  /// The distributors on the device.
  Future<List<UnifiedPushDistributor>> distributors();

  /// The distributor chosen last, unless the registration with it ended.
  Future<String?> distributor();

  /// The registration ended without the user's doing: the app waits for the
  /// user to choose a distributor again.
  Future<bool> registrationEnded();

  /// Chooses [distributor] and asks it for an endpoint, which comes as a
  /// [UnifiedPushNewEndpoint]. Registering again with the same distributor
  /// is how the app tells it that it is still there.
  Future<void> register(String distributor);

  /// Ends the registration, so that its endpoint delivers no more.
  Future<void> unregister();

  /// The endpoint of the registration, if it has one.
  Future<String?> endpoint();

  /// Lets go of what the connector holds while the app uses UnifiedPush,
  /// such as its name on the bus. The next call takes it again.
  Future<void> close();

  Stream<UnifiedPushEvent> get events;
}
