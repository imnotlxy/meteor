import 'package:meteor/models/json.dart';

/// Who is typing in a room, excluding the signed-in user, decoded from
/// `TypingUsersData` in `native/meteor-dto/src/typing.rs`.
class TypingUsers {
  final String roomId;
  final List<TypingUser> users;

  const TypingUsers({required this.roomId, required this.users});

  factory TypingUsers.fromJson(JsonMap json) => TypingUsers(
    roomId: json.string('roomId'),
    users: json.list('users', TypingUser.fromJson),
  );

  List<String> get displayNames => [for (final user in users) user.displayName];
}

class TypingUser {
  final String userId;
  final String displayName;

  const TypingUser({required this.userId, required this.displayName});

  factory TypingUser.fromJson(JsonMap json) => TypingUser(
    userId: json.string('userId'),
    displayName: json.string('displayName'),
  );
}
