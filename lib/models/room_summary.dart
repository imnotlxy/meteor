import 'package:meteor/models/json.dart';

/// Represents whether a room or DM participant presence is available.
enum PresenceState { online, offline, unknown }

/// A summary of a Matrix room's current state.
///
/// Contains information needed to display the room in a list, such as
/// name, avatar, last message, unread counts, and presence state.
class RoomSummary {
  final String id;
  final String name;
  final String? avatarUrl;
  final bool isInvited;
  final bool isEncrypted;
  final bool isPinned;
  final bool isDirect;
  final bool isSpace;
  final int activeMembersCount;
  final RoomMessageBrief? lastMessage;
  final int unreadCount;
  final int unreadMentionsCount;
  final PresenceState presenceState;

  const RoomSummary({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.isInvited = false,
    this.isEncrypted = false,
    this.isPinned = false,
    this.isDirect = false,
    this.isSpace = false,
    this.activeMembersCount = 0,
    this.lastMessage,
    this.unreadCount = 0,
    this.unreadMentionsCount = 0,
    this.presenceState = PresenceState.unknown,
  });

  /// Decodes `RoomSummaryData` from `native/hub/src/dto/rooms.rs`.
  factory RoomSummary.fromJson(JsonMap json) {
    final lastMessage = json.mapOrNull('lastMessage');
    return RoomSummary(
      id: json.string('id'),
      name: json.string('name'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isInvited: json.boolean('isInvited'),
      isEncrypted: json.boolean('isEncrypted'),
      isPinned: json.boolean('isPinned'),
      isDirect: json.boolean('isDirect'),
      isSpace: json.boolean('isSpace'),
      activeMembersCount: json.integer('activeMembersCount'),
      lastMessage: lastMessage == null
          ? null
          : RoomMessageBrief.fromJson(lastMessage),
      unreadCount: json.integer('unreadCount'),
      unreadMentionsCount: json.integer('unreadMentionsCount'),
      presenceState: enumFromJson(
        PresenceState.values,
        json.string('presenceState'),
      ),
    );
  }

  /// Whether the `m.direct` flag can be toggled for this room.
  bool get canToggleDirect => !isInvited && (isDirect || activeMembersCount == 2);

  RoomSummary copyWith({
    String? id,
    String? name,
    String? avatarUrl,
    bool? isInvited,
    bool? isEncrypted,
    bool? isPinned,
    bool? isDirect,
    bool? isSpace,
    int? activeMembersCount,
    RoomMessageBrief? lastMessage,
    int? unreadCount,
    int? unreadMentionsCount,
    PresenceState? presenceState,
  }) {
    return RoomSummary(
      id: id ?? this.id,
      name: name ?? this.name,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      isInvited: isInvited ?? this.isInvited,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      isPinned: isPinned ?? this.isPinned,
      isDirect: isDirect ?? this.isDirect,
      isSpace: isSpace ?? this.isSpace,
      activeMembersCount: activeMembersCount ?? this.activeMembersCount,
      lastMessage: lastMessage ?? this.lastMessage,
      unreadCount: unreadCount ?? this.unreadCount,
      unreadMentionsCount: unreadMentionsCount ?? this.unreadMentionsCount,
      presenceState: presenceState ?? this.presenceState,
    );
  }
}

/// A brief summary of a message in a room.
class RoomMessageBrief {
  final String content;
  final DateTime timestamp;
  final String senderId;
  final String senderName;
  final bool isOwnMessage;
  final bool isSystem;

  const RoomMessageBrief({
    required this.content,
    required this.timestamp,
    required this.senderId,
    required this.senderName,
    this.isOwnMessage = false,
    this.isSystem = false,
  });

  /// Short label of who sent this message, or null for system events whose
  /// content already names the actor (e.g. "Alice joined the room").
  String? get senderLabel {
    if (isSystem) return null;
    return isOwnMessage ? 'You' : senderName;
  }

  factory RoomMessageBrief.fromJson(JsonMap json) {
    return RoomMessageBrief(
      content: json.string('content'),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      senderId: json.string('senderId'),
      senderName: json.string('senderName'),
      isOwnMessage: json.boolean('isOwnMessage'),
      isSystem: json.boolean('isSystem'),
    );
  }
}
