import 'package:flutter/foundation.dart';
import 'package:meteor/models/json.dart';

/// What a kind of chat notifies for when a room has no rule of its own.
/// [mismatched] means the rules for its encrypted and unencrypted rooms
/// disagree; it is only ever read, never set.
enum DefaultNotificationMode { allMessages, mentionsOnly, mismatched }

enum ChatKind { direct, group }

/// The kinds of notification that have a switch of their own.
enum NotificationSwitch { roomMentions, invites, calls }

/// The account's notification defaults, kept in its server-side push rules,
/// decoded from `NotificationDefaultsData` in `native/meteor-dto/src/push.rs`.
/// A switch is null where the server has no rule for it.
@immutable
class NotificationDefaults {
  final DefaultNotificationMode directChats;
  final DefaultNotificationMode groupChats;
  final bool? roomMentions;
  final bool? invites;
  final bool? calls;

  const NotificationDefaults({
    required this.directChats,
    required this.groupChats,
    this.roomMentions,
    this.invites,
    this.calls,
  });

  factory NotificationDefaults.fromJson(JsonMap json) => NotificationDefaults(
    directChats: enumFromJson(
      DefaultNotificationMode.values,
      json.string('directChats'),
    ),
    groupChats: enumFromJson(
      DefaultNotificationMode.values,
      json.string('groupChats'),
    ),
    roomMentions: json.booleanOrNull('roomMentions'),
    invites: json.booleanOrNull('invites'),
    calls: json.booleanOrNull('calls'),
  );

  DefaultNotificationMode modeOf(ChatKind chats) => switch (chats) {
    ChatKind.direct => directChats,
    ChatKind.group => groupChats,
  };

  bool? switchOf(NotificationSwitch notificationSwitch) =>
      switch (notificationSwitch) {
        NotificationSwitch.roomMentions => roomMentions,
        NotificationSwitch.invites => invites,
        NotificationSwitch.calls => calls,
      };
}
