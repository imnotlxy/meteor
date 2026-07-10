import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// UI-facing account profile data derived from Rust signals.
class AccountProfile {
  final String matrixId;
  final String displayName;
  final String? avatarUrl;

  const AccountProfile({
    required this.matrixId,
    required this.displayName,
    this.avatarUrl,
  });
}

/// UI-facing discover room entry derived from Rust signals.
class DiscoverRoomEntry {
  final String roomId;
  final String name;
  final String alias;
  final String? avatarUrl;

  const DiscoverRoomEntry({
    required this.roomId,
    required this.name,
    required this.alias,
    this.avatarUrl,
  });
}

/// UI-facing direct chat user entry derived from Rust signals.
class DirectChatUserEntry {
  final String displayName;
  final String mxid;
  final String? avatarUrl;

  const DirectChatUserEntry({
    required this.displayName,
    required this.mxid,
    this.avatarUrl,
  });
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

extension RoomMembersResponseMapper on RoomMembersResponse {
  List<RoomMember> toUiModels() {
    return members.map((member) => member.toUiModel()).toList();
  }
}

extension RoomMemberDataMapper on RoomMemberData {
  RoomMember toUiModel() {
    return RoomMember(
      userId: userId,
      displayName: displayName,
      avatarUrl: avatarUrl,
      membership: membership.toUiModel(),
      role: role.toUiModel(),
      isCurrentUser: isCurrentUser,
    );
  }
}

extension RoomMemberMembershipDataMapper on RoomMemberMembershipData {
  RoomMemberMembership toUiModel() {
    return switch (this) {
      RoomMemberMembershipData.joined => RoomMemberMembership.joined,
      RoomMemberMembershipData.invited => RoomMemberMembership.invited,
    };
  }
}

extension RoomMemberRoleDataMapper on RoomMemberRoleData {
  RoomMemberRole toUiModel() {
    return switch (this) {
      RoomMemberRoleData.creator => RoomMemberRole.creator,
      RoomMemberRoleData.administrator => RoomMemberRole.administrator,
      RoomMemberRoleData.moderator => RoomMemberRole.moderator,
      RoomMemberRoleData.user => RoomMemberRole.user,
    };
  }
}

extension RoomMessageBriefDataMapper on RoomMessageBriefData {
  RoomMessageBrief toUiModel() {
    return RoomMessageBrief(
      content: content,
      timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMillis),
      senderId: senderId,
      senderName: senderName,
      isOwnMessage: isOwnMessage,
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
      audioSource: audioSource,
      audioMimeType: audioMimeType,
      audioDurationMillis: audioDurationMillis,
      audioSize: audioSize?.toInt(),
      audioWaveform: audioWaveform,
      isVoiceMessage: isVoiceMessage,
      fileSource: fileSource,
      fileName: fileName,
      fileMimeType: fileMimeType,
      fileSize: fileSize?.toInt(),
      poll: poll?.toUiModel(),
      timestamp: DateTime.fromMillisecondsSinceEpoch(timestampMillis),
      isMe: isMe,
      canDelete: canDelete,
      canEdit: canEdit,
      isEdited: isEdited,
      reactions: reactions
          .map(
            (reaction) => ChatMessageReaction(
              key: reaction.key,
              count: reaction.count,
              isMe: reaction.isMe,
            ),
          )
          .toList(),
      readReceiptUserIds: readReceiptUserIds,
      replyToEventId: replyToEventId,
    );
  }
}

extension ChatPollDataMapper on ChatPollData {
  ChatPoll toUiModel() {
    return ChatPoll(
      question: question,
      answers: answers
          .map(
            (answer) => ChatPollAnswer(
              id: answer.id,
              text: answer.text,
              voteCount: answer.voteCount,
              isSelected: answer.isSelected,
            ),
          )
          .toList(),
      totalVotes: totalVotes,
      maxSelections: maxSelections,
      resultsVisible: resultsVisible,
      isClosed: isClosed,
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
            avatarUrl: room.avatarUrl,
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
            avatarUrl: user.avatarUrl,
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
      avatarUrl: avatarUrl,
    );
  }
}

extension UpdateAccountProfileResponseMapper on UpdateAccountProfileResponse {
  AccountProfile? toUiModel() {
    final matrixId = this.matrixId;
    if (matrixId == null) {
      return null;
    }

    return AccountProfile(
      matrixId: matrixId,
      displayName: displayName ?? matrixId,
      avatarUrl: avatarUrl,
    );
  }
}
