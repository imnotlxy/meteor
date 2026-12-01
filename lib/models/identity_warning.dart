import 'package:meteor/models/json.dart';

export 'package:meteor/models/generated/verification.g.dart'
    show IdentityWarning, IdentityWarningKind, RoomIdentityWarnings;

/// Users whose stored encryption identity, or the user's trust in it,
/// changed. Kept as a set, which the room views ask of for every member.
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
