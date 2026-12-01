import 'package:meteor/models/generated/push.g.dart';

export 'package:meteor/models/generated/push.g.dart'
    show
        ChatKind,
        DefaultNotificationMode,
        NotificationDefaults,
        NotificationSwitch;

/// What the user interface asks of a [NotificationDefaults].
extension NotificationDefaultsReading on NotificationDefaults {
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
