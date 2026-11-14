import 'package:flutter/foundation.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/message_preview.dart';

/// How a room notifies, stored server-side as the account's push rules.
enum RoomNotificationMode { allMessages, mentionsOnly, mute }

/// Where a room sorts in the room list, kept as its `m.favourite` and
/// `m.lowpriority` tags.
enum RoomPriority { favourite, normal, lowPriority }

/// The one other person of a chat that is marked as direct with them alone.
class DirectPartner {
  final String userId;

  /// Whether they are in the chat or invited to it. Once they left, nobody
  /// reads what is written there, and messaging them takes another chat.
  final bool isPresent;

  const DirectPartner({required this.userId, required this.isPresent});

  /// Whether the chat is where [otherUserId] gets messages, which leaves
  /// nothing to offer for messaging them from it.
  bool reaches(String otherUserId) => isPresent && userId == otherUserId;

  /// Decodes `DirectPartnerData` from `native/meteor-dto/src/rooms.rs`.
  static DirectPartner? fromJsonOrNull(JsonMap? json) {
    if (json == null) return null;
    return DirectPartner(
      userId: json.string('userId'),
      isPresent: json.boolean('isPresent'),
    );
  }
}

/// A summary of a Matrix room's current state.
///
/// Contains information needed to display the room in a list, such as
/// name, avatar, last message, unread counts, and the direct chat partner.
class RoomSummary {
  final String id;
  final String name;
  final String? avatarUrl;
  final bool isInvited;
  final bool isEncrypted;

  /// Whether [isEncrypted] was proven either way. Right after joining, or on
  /// rejoining a room that may have turned encrypted meanwhile, it is not,
  /// and what would reveal the room's content to the homeserver waits.
  final bool isEncryptionKnown;
  final bool isPinned;

  /// Whether the room carries `m.lowpriority`; see [priority] for what counts
  /// when it also carries `m.favourite`.
  final bool isLowPriority;

  /// The `order` of the room's `m.favourite` tag: where it goes among the
  /// favourites, between 0 and 1. Null for favourites without one.
  final double? favouriteOrder;

  /// The custom folders the room is in, named after its `u.*` tags.
  final List<String> folders;
  final bool isDirect;
  final bool isSpace;
  final int activeMembersCount;

  /// Shown under a group chat's name; unlike [activeMembersCount], it leaves
  /// out invited users.
  final int joinedMembersCount;
  final RoomMessageBrief? lastMessage;
  final int unreadCount;
  final int unreadMentionsCount;

  /// The user's own "mark as unread" flag, separate from [unreadCount] so a
  /// room set aside for later never pretends to hold unread messages.
  final bool isMarkedUnread;

  /// The other member of a direct chat, whose presence the room list shows.
  final String? directUserId;

  /// Set only while the room is a chat with one person; [directUserId] names
  /// somebody in any room marked as direct, whoever else is in it.
  final DirectPartner? directPartner;

  /// The canonical alias first, then the alternative ones.
  final List<String> aliases;

  /// Display names of the members the server picked to describe the room.
  final List<String> heroNames;

  /// One-line preview of the unsent draft in the main timeline.
  final String? draftPreview;

  /// The room's own mode, or the account default when it has none.
  final RoomNotificationMode notificationMode;

  /// Who sent a pending invite; null for joined rooms.
  final Inviter? inviter;

  /// The room that replaced this one through an upgrade.
  final RoomSuccessor? successor;

  /// The room this one replaced through an upgrade.
  final RoomPredecessor? predecessor;

  /// Whether the user has moved on to [successor], which then stands in for
  /// this room in the room list.
  final bool isOutdatedVersion;

  /// MSC4278: whether others' images and videos show in the timeline before
  /// the user asks for each of them.
  final bool showsMediaPreviews;

  /// Whether the user's power level lets them send messages here.
  final bool canSendMessages;

  const RoomSummary({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.isInvited = false,
    this.isEncrypted = false,
    this.isEncryptionKnown = true,
    this.isPinned = false,
    this.isLowPriority = false,
    this.favouriteOrder,
    this.folders = const [],
    this.isDirect = false,
    this.isSpace = false,
    this.activeMembersCount = 0,
    this.joinedMembersCount = 0,
    this.lastMessage,
    this.unreadCount = 0,
    this.unreadMentionsCount = 0,
    this.isMarkedUnread = false,
    this.directUserId,
    this.directPartner,
    this.aliases = const [],
    this.heroNames = const [],
    this.draftPreview,
    this.notificationMode = RoomNotificationMode.allMessages,
    this.inviter,
    this.successor,
    this.predecessor,
    this.isOutdatedVersion = false,
    this.showsMediaPreviews = true,
    this.canSendMessages = true,
  });

  /// Decodes `RoomSummaryData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomSummary.fromJson(JsonMap json) {
    final lastMessage = json.mapOrNull('lastMessage');
    final inviter = json.mapOrNull('inviter');
    final successor = json.mapOrNull('successor');
    final predecessor = json.mapOrNull('predecessor');
    return RoomSummary(
      id: json.string('id'),
      name: json.string('name'),
      avatarUrl: json.stringOrNull('avatarUrl'),
      isInvited: json.boolean('isInvited'),
      isEncrypted: json.boolean('isEncrypted'),
      isEncryptionKnown: json.boolean('isEncryptionKnown'),
      isPinned: json.boolean('isPinned'),
      isLowPriority: json.boolean('isLowPriority'),
      favouriteOrder: json.doubleOrNull('favouriteOrder'),
      folders: json.stringList('folders'),
      isDirect: json.boolean('isDirect'),
      isSpace: json.boolean('isSpace'),
      activeMembersCount: json.integer('activeMembersCount'),
      joinedMembersCount: json.integer('joinedMembersCount'),
      lastMessage: lastMessage == null
          ? null
          : RoomMessageBrief.fromJson(lastMessage),
      unreadCount: json.integer('unreadCount'),
      unreadMentionsCount: json.integer('unreadMentionsCount'),
      isMarkedUnread: json.boolean('isMarkedUnread'),
      directUserId: json.stringOrNull('directUserId'),
      directPartner: DirectPartner.fromJsonOrNull(
        json.mapOrNull('directPartner'),
      ),
      aliases: json.stringList('aliases'),
      heroNames: json.stringList('heroNames'),
      draftPreview: json.stringOrNull('draftPreview'),
      notificationMode: enumFromJson(
        RoomNotificationMode.values,
        json.string('notificationMode'),
      ),
      inviter: inviter == null ? null : Inviter.fromJson(inviter),
      successor: successor == null ? null : RoomSuccessor.fromJson(successor),
      predecessor: predecessor == null
          ? null
          : RoomPredecessor.fromJson(predecessor),
      isOutdatedVersion: json.boolean('isOutdatedVersion'),
      showsMediaPreviews: json.boolean('showsMediaPreviews'),
      canSendMessages: json.boolean('canSendMessages'),
    );
  }

  /// Whether the `m.direct` flag can be toggled for this room.
  bool get canToggleDirect =>
      !isInvited && (isDirect || activeMembersCount == 2);

  /// A room carrying both tags, from another client or a change that
  /// stopped half way, stays a favourite until either is chosen again.
  RoomPriority get priority => isPinned
      ? RoomPriority.favourite
      : isLowPriority
      ? RoomPriority.lowPriority
      : RoomPriority.normal;

  /// Whether the room waits for the user, through unread messages or their
  /// own mark.
  bool get isUnread =>
      unreadCount > 0 || unreadMentionsCount > 0 || isMarkedUnread;

  /// The latest message of the room, which a reaction shown as [lastMessage]
  /// is not: the room keeps its place in lists and notifies by this one.
  RoomMessageBrief? get latestMessage =>
      lastMessage?.preview.type == MessagePreviewType.reaction
      ? lastMessage?.covered
      : lastMessage;

  /// The name before the room list preview of [lastMessage]. A one-to-one
  /// direct chat is already named after its partner, so their messages go
  /// unprefixed; a direct chat someone else joined, or one only marked as
  /// direct, keeps naming senders.
  String? lastMessageSenderLabel(AppLocalizations l10n) {
    final message = lastMessage;
    if (message == null) return null;
    final isFromPartner =
        !message.isOwnMessage &&
        isDirect &&
        activeMembersCount <= 2 &&
        message.senderId == directUserId;
    if (isFromPartner) return null;
    return message.senderLabel(l10n);
  }

  RoomSummary copyWith({
    String? id,
    String? name,
    String? avatarUrl,
    bool? isInvited,
    bool? isEncrypted,
    bool? isEncryptionKnown,
    bool? isPinned,
    bool? isLowPriority,
    double? favouriteOrder,
    List<String>? folders,
    bool? isDirect,
    bool? isSpace,
    int? activeMembersCount,
    int? joinedMembersCount,
    RoomMessageBrief? lastMessage,
    int? unreadCount,
    int? unreadMentionsCount,
    bool? isMarkedUnread,
    String? directUserId,
    DirectPartner? directPartner,
    List<String>? aliases,
    List<String>? heroNames,
    String? draftPreview,
    RoomNotificationMode? notificationMode,
    Inviter? inviter,
    RoomSuccessor? successor,
    RoomPredecessor? predecessor,
    bool? isOutdatedVersion,
    bool? showsMediaPreviews,
    bool? canSendMessages,
  }) {
    return RoomSummary(
      id: id ?? this.id,
      name: name ?? this.name,
      avatarUrl: avatarUrl ?? this.avatarUrl,
      isInvited: isInvited ?? this.isInvited,
      isEncrypted: isEncrypted ?? this.isEncrypted,
      isEncryptionKnown: isEncryptionKnown ?? this.isEncryptionKnown,
      isPinned: isPinned ?? this.isPinned,
      isLowPriority: isLowPriority ?? this.isLowPriority,
      favouriteOrder: favouriteOrder ?? this.favouriteOrder,
      folders: folders ?? this.folders,
      isDirect: isDirect ?? this.isDirect,
      isSpace: isSpace ?? this.isSpace,
      activeMembersCount: activeMembersCount ?? this.activeMembersCount,
      joinedMembersCount: joinedMembersCount ?? this.joinedMembersCount,
      lastMessage: lastMessage ?? this.lastMessage,
      unreadCount: unreadCount ?? this.unreadCount,
      unreadMentionsCount: unreadMentionsCount ?? this.unreadMentionsCount,
      isMarkedUnread: isMarkedUnread ?? this.isMarkedUnread,
      directUserId: directUserId ?? this.directUserId,
      directPartner: directPartner ?? this.directPartner,
      aliases: aliases ?? this.aliases,
      heroNames: heroNames ?? this.heroNames,
      draftPreview: draftPreview ?? this.draftPreview,
      notificationMode: notificationMode ?? this.notificationMode,
      inviter: inviter ?? this.inviter,
      successor: successor ?? this.successor,
      predecessor: predecessor ?? this.predecessor,
      isOutdatedVersion: isOutdatedVersion ?? this.isOutdatedVersion,
      showsMediaPreviews: showsMediaPreviews ?? this.showsMediaPreviews,
      canSendMessages: canSendMessages ?? this.canSendMessages,
    );
  }
}

/// The user who sent a pending invite.
class Inviter {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  const Inviter({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
  });

  /// Decodes `InviterData` from `native/meteor-dto/src/rooms.rs`.
  factory Inviter.fromJson(JsonMap json) => Inviter(
    userId: json.string('userId'),
    displayName: json.string('displayName'),
    avatarUrl: json.stringOrNull('avatarUrl'),
  );
}

/// The room that replaced an upgraded one.
class RoomSuccessor {
  final String roomId;

  const RoomSuccessor({required this.roomId});

  /// Decodes `RoomSuccessorData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomSuccessor.fromJson(JsonMap json) =>
      RoomSuccessor(roomId: json.string('roomId'));

  @override
  bool operator ==(Object other) =>
      other is RoomSuccessor && other.roomId == roomId;

  @override
  int get hashCode => roomId.hashCode;
}

/// The room an upgraded room replaced, whose history stays there.
class RoomPredecessor {
  final String roomId;

  /// Servers to reach the old room through, for when the user is not in it.
  final List<String> via;

  const RoomPredecessor({required this.roomId, this.via = const []});

  /// Decodes `RoomPredecessorData` from `native/meteor-dto/src/rooms.rs`.
  factory RoomPredecessor.fromJson(JsonMap json) => RoomPredecessor(
    roomId: json.string('roomId'),
    via: json.stringList('via'),
  );

  @override
  bool operator ==(Object other) =>
      other is RoomPredecessor &&
      other.roomId == roomId &&
      listEquals(other.via, via);

  @override
  int get hashCode => Object.hash(roomId, Object.hashAll(via));
}

/// A brief summary of a message in a room.
class RoomMessageBrief {
  /// Null for local echoes and invites.
  final String? eventId;
  final MessagePreview preview;
  final DateTime timestamp;
  final String senderId;
  final String senderName;
  final String? senderAvatarUrl;
  final bool isOwnMessage;
  final bool isSystem;

  /// Whether this message itself highlights the current user per their push
  /// rules, unlike [RoomSummary.unreadMentionsCount] which also counts older
  /// unread mentions.
  final bool isMention;

  /// An edit standing in for its original, which is not loaded: [eventId] is
  /// the original's but [timestamp] the edit's, so it is no new message.
  final bool isReplacement;

  /// Undecrypted with its key perhaps on the way: nothing is to be told of
  /// this message yet, not even that it can't be read.
  final bool awaitsKey;

  /// How the call this message tells of rang for the user when it came;
  /// `null` for any other message, and a call that did not ring.
  final IncomingCallKind? ringing;

  /// Under a reaction, the message the room would show without it.
  final RoomMessageBrief? covered;

  const RoomMessageBrief({
    this.eventId,
    required this.preview,
    required this.timestamp,
    required this.senderId,
    required this.senderName,
    this.senderAvatarUrl,
    this.isOwnMessage = false,
    this.isSystem = false,
    this.isMention = false,
    this.isReplacement = false,
    this.awaitsKey = false,
    this.ringing,
    this.covered,
  });

  /// What a list shows of this message.
  MessagePreview? get shownPreview => awaitsKey ? null : preview;

  /// Short label of who sent this message, or null for system events whose
  /// content already names the actor (e.g. "Alice joined the room").
  String? senderLabel(AppLocalizations l10n) {
    if (isSystem) return null;
    return isOwnMessage ? l10n.roomTileSenderYou : senderName;
  }

  factory RoomMessageBrief.fromJson(JsonMap json) {
    final covered = json.mapOrNull('covered');
    return RoomMessageBrief(
      eventId: json.stringOrNull('eventId'),
      preview: MessagePreview.fromJson(json.mapOrNull('preview')!),
      timestamp: DateTime.fromMillisecondsSinceEpoch(
        json.integer('timestampMillis'),
      ),
      senderId: json.string('senderId'),
      senderName: json.string('senderName'),
      senderAvatarUrl: json.stringOrNull('senderAvatarUrl'),
      isOwnMessage: json.boolean('isOwnMessage'),
      isSystem: json.boolean('isSystem'),
      isMention: json.boolean('isMention'),
      isReplacement: json.boolean('isReplacement'),
      awaitsKey: json.booleanOrNull('awaitsKey') ?? false,
      ringing: enumFromJsonOrNull(
        IncomingCallKind.values,
        json.stringOrNull('ringing'),
      ),
      covered: covered == null ? null : RoomMessageBrief.fromJson(covered),
    );
  }
}
