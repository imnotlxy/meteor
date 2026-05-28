import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// UI-facing account profile data derived from Rust signals.
class AccountProfile {
  final String matrixId;
  final String displayName;

  const AccountProfile({required this.matrixId, required this.displayName});
}

/// UI-facing discover room entry derived from Rust signals.
class DiscoverRoomEntry {
  final String roomId;
  final String name;
  final String alias;

  const DiscoverRoomEntry({
    required this.roomId,
    required this.name,
    required this.alias,
  });
}

/// UI-facing direct chat user entry derived from Rust signals.
class DirectChatUserEntry {
  final String displayName;
  final String mxid;

  const DirectChatUserEntry({required this.displayName, required this.mxid});
}

extension RoomSummaryDataMapper on RoomSummaryData {
  RoomSummary toUiModel() {
    return RoomSummary(
      id: id,
      name: name,
      avatarUrl: avatarUrl,
      isInvited: isInvited,
      isEncrypted: isEncrypted,
      isPinned: isPinned,
      lastMessage: lastMessage?.toUiModel(),
      unreadCount: unreadCount,
      unreadMentionsCount: unreadMentionsCount,
      presenceState: presenceState.toUiModel(),
    );
  }
}

extension RoomListResponseMapper on RoomListResponse {
  List<RoomSummary> toUiModels() {
    return rooms.map((room) => room.toUiModel()).toList();
  }
}

extension RoomMessageBriefDataMapper on RoomMessageBriefData {
  RoomMessageBrief toUiModel() {
    return RoomMessageBrief(
      content: content,
      timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMillis),
      senderName: senderName,
    );
  }
}

extension PresenceStateDataMapper on PresenceStateData {
  PresenceState toUiModel() {
    return switch (this) {
      PresenceStateData.online => PresenceState.online,
      PresenceStateData.offline => PresenceState.offline,
      PresenceStateData.unknown => PresenceState.unknown,
    };
  }
}

extension ChatMessageDataMapper on ChatMessageData {
  ChatMessage toUiModel() {
    return ChatMessage(
      id: id,
      eventId: eventId,
      isSystem: isSystem,
      senderId: senderId,
      senderName: senderName,
      senderAvatarUrl: senderAvatarUrl,
      body: body,
      formattedBody: formattedBody,
      imageSource: imageSource,
      imageThumbnailSource: imageThumbnailSource,
      imageWidth: imageWidth,
      imageHeight: imageHeight,
      timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMillis),
      isMe: isMe,
      canDelete: canDelete,
    );
  }
}

extension ChatMessagesResponseMapper on ChatMessagesResponse {
  List<ChatMessage> toUiModels() {
    return messages.map((message) => message.toUiModel()).toList();
  }
}

extension DiscoverRoomsResponseMapper on DiscoverRoomsResponse {
  List<DiscoverRoomEntry> toUiModels() {
    return rooms
        .map(
          (room) => DiscoverRoomEntry(
            roomId: room.roomId,
            name: room.name,
            alias: room.alias,
          ),
        )
        .toList();
  }
}

extension DirectChatUsersResponseMapper on DirectChatUsersResponse {
  List<DirectChatUserEntry> toUiModels() {
    return users
        .map(
          (user) => DirectChatUserEntry(
            displayName: user.displayName,
            mxid: user.mxid,
          ),
        )
        .toList();
  }
}

extension AccountInfoResponseMapper on AccountInfoResponse {
  AccountProfile? toUiModel() {
    final matrixId = this.matrixId;
    if (matrixId == null) {
      return null;
    }

    return AccountProfile(
      matrixId: matrixId,
      displayName: displayName ?? matrixId,
    );
  }
}
