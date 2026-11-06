import 'package:meteor/models/json.dart';

/// How a room member's encryption identity changed.
enum IdentityWarningKind {
  /// An identity the user never verified changed since they last accepted
  /// it.
  pinViolation,

  /// An identity the user had verified changed.
  verificationViolation,
}

/// The members of a room whose identity changed without the user having
/// accepted it yet, decoded from `RoomIdentityWarningsData` in
/// `native/meteor-dto/src/verification.rs`.
class RoomIdentityWarnings {
  final String roomId;
  final List<IdentityWarning> warnings;

  const RoomIdentityWarnings({required this.roomId, required this.warnings});

  factory RoomIdentityWarnings.fromJson(JsonMap json) => RoomIdentityWarnings(
    roomId: json.string('roomId'),
    warnings: json.list('warnings', IdentityWarning.fromJson),
  );
}

class IdentityWarning {
  final String userId;
  final String displayName;
  final IdentityWarningKind kind;

  const IdentityWarning({
    required this.userId,
    required this.displayName,
    required this.kind,
  });

  factory IdentityWarning.fromJson(JsonMap json) => IdentityWarning(
    userId: json.string('userId'),
    displayName: json.string('displayName'),
    kind: enumFromJson(IdentityWarningKind.values, json.string('kind')),
  );
}

/// Users whose stored encryption identity, or the user's trust in it,
/// changed, decoded from `UserIdentitiesChangedData` in
/// `native/meteor-dto/src/verification.rs`.
class UserIdentitiesChanged {
  final Set<String> userIds;

  /// Whether any other identity counts as verified hangs on the user's own,
  /// so its change may concern everybody.
  final bool ownIdentityChanged;

  const UserIdentitiesChanged({
    required this.userIds,
    required this.ownIdentityChanged,
  });

  factory UserIdentitiesChanged.fromJson(JsonMap json) => UserIdentitiesChanged(
    userIds: json.stringList('userIds').toSet(),
    ownIdentityChanged: json.boolean('ownIdentityChanged'),
  );

  bool concerns(String userId) =>
      ownIdentityChanged || userIds.contains(userId);
}
