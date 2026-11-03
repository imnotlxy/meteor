import 'dart:typed_data';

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

/// What saving the profile does to the account avatar.
sealed class AvatarChange {
  const AvatarChange();

  JsonMap toJson();
}

final class KeepAvatar extends AvatarChange {
  const KeepAvatar();

  @override
  JsonMap toJson() => {'kind': 'keep'};
}

final class ReplaceAvatar extends AvatarChange {
  const ReplaceAvatar(this.bytes, {this.contentType});

  /// Sent as the command payload, not in [toJson].
  final Uint8List bytes;
  final String? contentType;

  @override
  JsonMap toJson() => {'kind': 'replace', 'contentType': contentType};
}

final class RemoveAvatar extends AvatarChange {
  const RemoveAvatar();

  @override
  JsonMap toJson() => {'kind': 'remove'};
}
