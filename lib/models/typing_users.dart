import 'package:meteor/models/generated/typing.g.dart';

export 'package:meteor/models/generated/typing.g.dart'
    show TypingUser, TypingUsers;

/// What the user interface asks of a [TypingUsers].
extension TypingUsersReading on TypingUsers {
  List<String> get displayNames => [for (final user in users) user.displayName];
}
