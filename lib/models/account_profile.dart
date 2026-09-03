import 'package:meteor/models/json.dart';

/// UI-facing account profile of the signed-in user.
class AccountProfile {
  final String matrixId;
  final String displayName;
  final String? avatarUrl;

  const AccountProfile({
    required this.matrixId,
    required this.displayName,
    this.avatarUrl,
  });

  factory AccountProfile.fromJson(JsonMap json) {
    return AccountProfile(
      matrixId: json.string('matrixId'),
      displayName: json.string('displayName'),
      avatarUrl: json.stringOrNull('avatarUrl'),
    );
  }
}
