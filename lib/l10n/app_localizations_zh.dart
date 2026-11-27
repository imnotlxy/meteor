// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for Chinese (`zh`).
class AppLocalizationsZh extends AppLocalizations {
  AppLocalizationsZh([String locale = 'zh']) : super(locale);

  @override
  String get ok => 'OK';

  @override
  String get cancel => 'Cancel';

  @override
  String get close => 'Close';

  @override
  String get errorNetwork => 'No network connection';

  @override
  String get errorTimeout => 'The request timed out';

  @override
  String get errorRateLimited => 'Too many requests, try again later';

  @override
  String get errorForbidden => 'Not allowed';

  @override
  String get errorUserDeactivated => 'This account has been deactivated';

  @override
  String get errorUserLocked => 'This account has been locked by the server';

  @override
  String get errorLoginCancelled => 'The sign-in was cancelled in the browser';

  @override
  String get errorNotFound => 'Not found';

  @override
  String get errorSessionEnded => 'You were signed out';

  @override
  String get errorTooLarge => 'The file is too large';

  @override
  String get errorUnsupported => 'The server doesn\'t support this';

  @override
  String get errorServer => 'Server error';

  @override
  String get errorInvalid => 'The request was not accepted';

  @override
  String get errorAddressInUse => 'This address is already taken';

  @override
  String get errorInvalidServerAddress =>
      'This doesn\'t look like a server address. Enter a name like example.org or a URL like https://matrix.example.org';

  @override
  String get errorServerNotFound =>
      'Could not find this server. Check the address and your network connection';

  @override
  String get errorNotMatrixServer =>
      'There is a server at this address, but it isn\'t a Matrix homeserver';

  @override
  String get errorInsecureDiscovery =>
      'The server was looked up over HTTPS, but names a homeserver that doesn\'t use it';

  @override
  String get errorSyncKeepsFailing =>
      'The homeserver can be reached, but syncing with it keeps failing';

  @override
  String get errorIncorrectPassword => 'Incorrect password';

  @override
  String get errorAccountExists => 'This account is already signed in';

  @override
  String get errorAccountInUse =>
      'This account is open in another Meteor window';

  @override
  String get errorWrongAccount => 'This is a different account.';

  @override
  String get errorRefreshTokensRequired =>
      'This server requires refresh tokens, which Meteor doesn\'t support for password login yet.';

  @override
  String get errorUnknown => 'Something went wrong';

  @override
  String errorWithReason(String action, String reason) {
    return '$action: $reason';
  }

  @override
  String get save => 'Save';

  @override
  String get delete => 'Delete';

  @override
  String get remove => 'Remove';

  @override
  String get retry => 'Retry';

  @override
  String get copy => 'Copy';

  @override
  String get edit => 'Edit';

  @override
  String get done => 'Done';

  @override
  String get settingsLanguage => 'Language';

  @override
  String get settingsLanguageFollowSystem => 'Follow system';

  @override
  String get yesterday => 'Yesterday';

  @override
  String get presenceOnline => 'Online';

  @override
  String get presenceIdle => 'Idle';

  @override
  String get presenceOffline => 'Offline';

  @override
  String presenceWithStatusMessage(String presence, String statusMessage) {
    return '$presence · $statusMessage';
  }

  @override
  String get presenceLastSeenJustNow => 'Last seen just now';

  @override
  String presenceLastSeenMinutesAgo(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other: 'Last seen $minutes min ago',
      one: 'Last seen 1 min ago',
    );
    return '$_temp0';
  }

  @override
  String presenceLastSeenHoursAgo(int hours) {
    String _temp0 = intl.Intl.pluralLogic(
      hours,
      locale: localeName,
      other: 'Last seen $hours h ago',
      one: 'Last seen 1 h ago',
    );
    return '$_temp0';
  }

  @override
  String get presenceLastSeenYesterday => 'Last seen yesterday';

  @override
  String presenceLastSeenDaysAgo(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: 'Last seen $days days ago',
      one: 'Last seen 1 day ago',
    );
    return '$_temp0';
  }

  @override
  String get presenceLastSeenOverAMonthAgo => 'Last seen over a month ago';

  @override
  String get formattingBold => 'Bold';

  @override
  String get formattingItalic => 'Italic';

  @override
  String get formattingUnderline => 'Underline';

  @override
  String get formattingStrikethrough => 'Strikethrough';

  @override
  String get formattingMonospace => 'Monospace';

  @override
  String get formattingSpoiler => 'Spoiler';

  @override
  String get formattingLink => 'Link';

  @override
  String get formattingQuote => 'Quote';

  @override
  String get formattingClear => 'Clear formatting';

  @override
  String formattingActionTooltip(String action, String shortcut) {
    return '$action ($shortcut)';
  }

  @override
  String get formattingFormatMenuItem => 'Format';

  @override
  String get formattingInvalidUrl => 'Enter a valid URL';

  @override
  String get formattingEditLink => 'Edit link';

  @override
  String get formattingAddLink => 'Add link';

  @override
  String get formattingUrlLabel => 'URL';

  @override
  String get formattingApplyLink => 'Apply';

  @override
  String get clearSearch => 'Clear search';

  @override
  String get forwardTitle => 'Forward';

  @override
  String get forwardSearchHint => 'Search chats';

  @override
  String get forwardRecentChats => 'Recent chats';

  @override
  String get forwardSearchResults => 'Results';

  @override
  String forwardSkippedMessages(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count messages could not be forwarded.',
      one: '1 message could not be forwarded.',
    );
    return '$_temp0';
  }

  @override
  String forwardResultWithSkipped(String summary, String skippedNote) {
    return '$summary $skippedNote';
  }

  @override
  String forwardedToChat(String chat) {
    return 'Forwarded to $chat.';
  }

  @override
  String forwardedToChats(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Forwarded to $count chats.',
      one: 'Forwarded to 1 chat.',
    );
    return '$_temp0';
  }

  @override
  String forwardFailed(String chats) {
    return 'Couldn\'t forward to $chats';
  }

  @override
  String forwardFailedWithReason(String chats, String error) {
    return 'Couldn\'t forward to $chats: $error';
  }

  @override
  String get forwardFailedGeneric => 'Couldn\'t forward';

  @override
  String forwardPartiallyFailed(int total, int forwarded, String failedChats) {
    String _temp0 = intl.Intl.pluralLogic(
      total,
      locale: localeName,
      other:
          'Forwarded to $forwarded of $total chats. Couldn\'t forward to $failedChats.',
      one:
          'Forwarded to $forwarded of 1 chat. Couldn\'t forward to $failedChats.',
    );
    return '$_temp0';
  }

  @override
  String get forwardChatListSeparator => ', ';

  @override
  String forwardMessageCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count messages',
      one: '1 message',
    );
    return '$_temp0';
  }

  @override
  String get forwardYourMessage => 'Your message';

  @override
  String forwardMessageFrom(String sender) {
    return 'Message from $sender';
  }

  @override
  String forwardPreviewWithSender(String sender, String preview) {
    return '$sender: $preview';
  }

  @override
  String forwardRemoveChat(String chat) {
    return 'Remove $chat';
  }

  @override
  String get forwardDirectChat => 'Direct chat';

  @override
  String forwardMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String forwardToChats(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Forward to $count chats',
      one: 'Forward to 1 chat',
    );
    return '$_temp0';
  }

  @override
  String get forwardInProgress => 'Forwarding…';

  @override
  String get forwardNoMatchingChats => 'No matching chats';

  @override
  String get forwardNoChats => 'No chats available';

  @override
  String get roomDetailsTitle => 'Room details';

  @override
  String get roomDetailsLoadFailed => 'Could not load room details';

  @override
  String get roomDetailsNicknameSaveFailed => 'Could not save nickname';

  @override
  String get roomDetailsYouInThisRoom => 'You in this room';

  @override
  String get roomDetailsRoomSection => 'Room';

  @override
  String get roomDetailsDirectUserSection => 'Chatting with';

  @override
  String get roomDetailsMembers => 'Members';

  @override
  String roomDetailsMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String get roomDetailsInviteUsers => 'Invite users';

  @override
  String get roomDetailsCopyLink => 'Copy room link';

  @override
  String get roomDetailsMedia => 'Media';

  @override
  String get roomMediaTitle => 'Media';

  @override
  String get roomMediaEmpty => 'No images or videos in this room yet';

  @override
  String get roomMediaLoadFailed => 'Couldn\'t load media';

  @override
  String roomMediaImageLabel(String name) {
    return 'Image $name';
  }

  @override
  String roomMediaVideoLabel(String name) {
    return 'Video $name';
  }

  @override
  String get roomDetailsEncrypted => 'Encrypted';

  @override
  String get roomDetailsDirectChat => 'Direct chat';

  @override
  String get roomDetailsMyNickname => 'My nickname in this room';

  @override
  String get roomDetailsNicknameHint => 'Your account name';

  @override
  String get roomDetailsNicknameHelp =>
      'Only visible in this room. Leave empty to use your account name.';

  @override
  String get roomDetailsClearNickname => 'Clear nickname';

  @override
  String get roomProfileEdit => 'Edit room profile';

  @override
  String get roomProfileEditTitle => 'Edit room profile';

  @override
  String get roomProfileName => 'Room name';

  @override
  String get roomProfileNameHelp =>
      'Leave empty to name the room after its members';

  @override
  String get roomProfileNameNotAllowed =>
      'Your role in this room can\'t change its name';

  @override
  String get roomProfileTopic => 'Topic';

  @override
  String get roomProfileTopicHelp => 'Leave empty to remove the topic';

  @override
  String get roomProfileTopicNotAllowed =>
      'Your role in this room can\'t change its topic';

  @override
  String get roomProfileAvatarNotAllowed =>
      'Your role in this room can\'t change its avatar';

  @override
  String get roomProfileChangeAvatar => 'Choose avatar';

  @override
  String get avatarChooseImage => 'Choose image';

  @override
  String get avatarRemove => 'Remove avatar';

  @override
  String get roomProfileDirectChatAvatarHint =>
      'This is the room\'s avatar. The chat keeps showing the other person\'s avatar while they have one.';

  @override
  String get roomProfileSaving => 'Saving…';

  @override
  String get roomProfileNameSaveFailed => 'Could not change the room name';

  @override
  String get roomProfileTopicSaveFailed => 'Could not change the topic';

  @override
  String get roomProfileAvatarSaveFailed => 'Could not change the avatar';

  @override
  String get roomProfileAvatarRemoveFailed => 'Could not remove the avatar';

  @override
  String roomProfileSaveForbidden(String action) {
    return '$action: your role in this room no longer allows it. Your edits are kept.';
  }

  @override
  String membersUnbanFailed(String name) {
    return 'Could not unban $name';
  }

  @override
  String get membersTitle => 'Members';

  @override
  String get membersLoadFailed => 'Could not load members';

  @override
  String get membersInviteUsers => 'Invite users';

  @override
  String get membersRefresh => 'Refresh members';

  @override
  String get membersSearchResults => 'Search results';

  @override
  String get membersRoomMembers => 'Room members';

  @override
  String get membersBanned => 'Banned';

  @override
  String get membersLeft => 'Left';

  @override
  String membersMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String membersUserCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count users',
      one: '1 user',
    );
    return '$_temp0';
  }

  @override
  String membersPeopleInRoom(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count people in this room',
      one: '1 person in this room',
    );
    return '$_temp0';
  }

  @override
  String get membersJoined => 'Joined';

  @override
  String get membersInvited => 'Invited';

  @override
  String get membersStaff => 'Staff';

  @override
  String get membersSearchHint => 'Search member';

  @override
  String get membersUnban => 'Unban';

  @override
  String get memberBadgeYou => 'You';

  @override
  String get memberRoleCreator => 'Creator';

  @override
  String get memberRoleAdmin => 'Admin';

  @override
  String get memberRoleModerator => 'Moderator';

  @override
  String get memberRoleMember => 'Member';

  @override
  String get membersLoading => 'Loading members…';

  @override
  String get membersEmptyTitle => 'No members found.';

  @override
  String get membersEmptyDescription =>
      'This room has no active members to display yet.';

  @override
  String membersNoMatches(String query) {
    return 'No matches for \"$query\"';
  }

  @override
  String get membersNoMatchesHint =>
      'Try searching by display name or Matrix ID.';

  @override
  String membersUnbanTitle(String name) {
    return 'Unban $name?';
  }

  @override
  String get membersUnbanDescription =>
      'They will be able to join this room again if invited or if the room is public.';

  @override
  String get membersActions => 'Member actions';

  @override
  String get membersKick => 'Remove from room';

  @override
  String get membersRevokeInvite => 'Revoke invitation';

  @override
  String get membersBan => 'Ban';

  @override
  String get membersChangeRole => 'Change role';

  @override
  String membersKickTitle(String name) {
    return 'Remove $name from this room?';
  }

  @override
  String get membersKickDescription =>
      'They can join again if invited or if the room is public. Their messages stay in the room.';

  @override
  String get membersKickConfirm => 'Remove';

  @override
  String membersKickFailed(String name) {
    return 'Could not remove $name';
  }

  @override
  String membersRevokeInviteTitle(String name) {
    return 'Revoke the invitation for $name?';
  }

  @override
  String get membersRevokeInviteDescription =>
      'They will no longer be able to join with this invitation.';

  @override
  String get membersRevokeInviteConfirm => 'Revoke';

  @override
  String membersRevokeInviteFailed(String name) {
    return 'Could not revoke the invitation for $name';
  }

  @override
  String membersBanTitle(String name) {
    return 'Ban $name?';
  }

  @override
  String get membersBanDescription =>
      'They will be removed from the room and cannot join again until someone lifts the ban.';

  @override
  String membersBanFailed(String name) {
    return 'Could not ban $name';
  }

  @override
  String get membersReason => 'Reason (optional)';

  @override
  String get membersReasonHelp => 'Everyone in the room can see it';

  @override
  String get membersApplying => 'Applying…';

  @override
  String membersActionForbidden(String action) {
    return '$action: your role in this room does not allow it any more.';
  }

  @override
  String membersChangeRoleTitle(String name) {
    return 'Change the role of $name';
  }

  @override
  String get membersChangeOwnRoleTitle => 'Change your role';

  @override
  String membersRoleChangeFailed(String name) {
    return 'Could not change the role of $name';
  }

  @override
  String get memberRoleCustom => 'Custom level';

  @override
  String memberRoleWithLevel(String role, int level) {
    return '$role ($level)';
  }

  @override
  String membersPowerLevel(int level) {
    return 'Power level $level';
  }

  @override
  String get membersCustomLevel => 'Power level';

  @override
  String membersCustomLevelHelp(int max) {
    return 'At most $max';
  }

  @override
  String membersCustomLevelInvalid(int max) {
    return 'Enter a whole number no higher than $max';
  }

  @override
  String get membersCustomLevelNotANumber => 'Enter a whole number';

  @override
  String membersRoleChange(String from, String to) {
    return '$from → $to';
  }

  @override
  String get membersDemoteSelfWarning =>
      'You are lowering your own role. You cannot undo this yourself: only someone with a higher role can raise it again.';

  @override
  String membersPromoteToOwnLevelWarning(String name) {
    return '$name will have the same level as you. You will no longer be able to change their role, remove or ban them.';
  }

  @override
  String get userProfileVerificationRequestSent => 'Verification request sent';

  @override
  String get userProfileBlockTitle => 'Block user?';

  @override
  String userProfileBlockDescription(String name) {
    return 'Messages and invitations from $name will be ignored. This does not remove them from shared rooms.';
  }

  @override
  String get userProfileBlock => 'Block';

  @override
  String get userProfileUserBlocked => 'User blocked';

  @override
  String get userProfileUserUnblocked => 'User unblocked';

  @override
  String get userProfileBlockFailed => 'Could not block user';

  @override
  String get userProfileUnblockFailed => 'Could not unblock user';

  @override
  String get userProfileVerificationRequestFailed =>
      'Could not send verification request';

  @override
  String get userProfileLoadBlockStateFailed => 'Could not load block status';

  @override
  String get userProfileMatrixIdCopied => 'Matrix ID copied';

  @override
  String get userProfileTitle => 'Profile';

  @override
  String get userProfileCopyLink => 'Copy link to profile';

  @override
  String get userProfileUnblockUser => 'Unblock user';

  @override
  String get userProfileBlockUser => 'Block user';

  @override
  String get userProfileOpening => 'Opening…';

  @override
  String get userProfileMessage => 'Message';

  @override
  String get userProfileStartingVerification => 'Starting…';

  @override
  String get userProfileVerified => 'Verified';

  @override
  String get userProfileVerify => 'Verify';

  @override
  String inviteSentTo(String userId) {
    return 'Invite sent to $userId';
  }

  @override
  String inviteFailed(String userId) {
    return 'Could not invite $userId';
  }

  @override
  String inviteToRoomTitle(String roomName) {
    return 'Invite to $roomName';
  }

  @override
  String get inviteSearchHint => '@user:example.com or display name';

  @override
  String get inviteSearchEmpty => 'Search for a Matrix user to invite.';

  @override
  String get composeEditingCaption => 'Editing caption';

  @override
  String get composeEditingMessage => 'Editing message';

  @override
  String composeReplyingTo(String name) {
    return 'Replying to $name';
  }

  @override
  String get composeCancelEdit => 'Cancel edit';

  @override
  String get composeCancelReply => 'Cancel reply';

  @override
  String get composeAttachMedia => 'Media';

  @override
  String get composeAttachCamera => 'Camera';

  @override
  String get composeAttachTakePhoto => 'Take photo';

  @override
  String get composeAttachRecordVideo => 'Record video';

  @override
  String get composeNoCameraApp => 'No camera app is available';

  @override
  String get composeAttachFile => 'File';

  @override
  String get composeAttachPoll => 'Poll';

  @override
  String get composeAttach => 'Attach';

  @override
  String composeSuggestionCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count suggestions',
      one: '1 suggestion',
    );
    return '$_temp0';
  }

  @override
  String get composeCommandMe => 'Send an action, like “/me waves”';

  @override
  String get composeCommandShrug => 'Put ¯\\_(ツ)_/¯ in front of the message';

  @override
  String get composeCommandSpoiler => 'Send the message as a spoiler';

  @override
  String get composeCommandMarkdown => 'Send this message with Markdown';

  @override
  String get composeCommandPlain => 'Send this message without Markdown';

  @override
  String composeCommandSemanticLabel(String command, String description) {
    return 'Command $command: $description';
  }

  @override
  String get composeStickersAndEmoji => 'Stickers and emoji';

  @override
  String get composeEditMessageHint => 'Edit message';

  @override
  String get composeMessageHint => 'Write a message';

  @override
  String get composeThreadReplyHint => 'Reply in thread';

  @override
  String get composeRecording => 'Recording…';

  @override
  String get composeClearRecording => 'Clear recording';

  @override
  String get composeUnableToPlay => 'Unable to play';

  @override
  String get composeSaveEdit => 'Save edit';

  @override
  String get composeSendMessage => 'Send message';

  @override
  String get voiceRecordLabel => 'Voice message';

  @override
  String get voiceRecordValueRecording => 'Recording';

  @override
  String get voiceRecordValueNotRecording => 'Not recording';

  @override
  String get voiceRecordHintStart =>
      'Press and hold to record, or activate to start recording.';

  @override
  String get voiceRecordTooltipStart => 'Record a voice message';

  @override
  String get voiceRecordSlideToCancel => 'Slide to cancel';

  @override
  String get voiceRecordReleaseToCancel => 'Release to cancel';

  @override
  String get voiceRecordSlideUpToLock => 'Slide up to lock';

  @override
  String get voiceRecordCancel => 'Cancel recording';

  @override
  String get voiceRecordPause => 'Pause recording';

  @override
  String get voiceRecordResume => 'Continue recording';

  @override
  String get attachmentSendOriginal => 'Send original';

  @override
  String attachmentMetadataNotRemovable(String toggle) {
    return 'Location and other details cannot be removed from this image, so it cannot be sent yet. To send it as is, details included, turn on $toggle; otherwise remove it with ×.';
  }

  @override
  String get attachmentSendOriginalDescription =>
      'Full size, with location and other photo data';

  @override
  String get attachmentSendOriginalVideo => 'Send original';

  @override
  String get attachmentSendOriginalVideoDescription =>
      'With location and other recording details';

  @override
  String get attachmentSendOriginalMedia => 'Send original';

  @override
  String get attachmentSendOriginalMediaDescription =>
      'Full-size images; images and videos keep location and other details';

  @override
  String attachmentVideoMetadataNotRemovable(String toggle) {
    return 'Location and other details cannot be removed from this video, so it cannot be sent yet. To send it as is, details included, turn on $toggle; otherwise remove it with ×.';
  }

  @override
  String get chatRoomMarkAsSpoiler => 'Mark as spoiler';

  @override
  String get chatRoomSpoilerDescription => 'Blurred until tapped';

  @override
  String get chatRoomSend => 'Send';

  @override
  String get chatRoomPngImageFileType => 'PNG image';

  @override
  String get chatRoomJumpTargetUnavailable => 'Couldn\'t load this message';

  @override
  String get chatRoomJumpToLatest => 'Jump to latest messages';

  @override
  String get chatRoomScrollToBottom => 'Scroll to bottom';

  @override
  String chatRoomNewMessageCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count new messages',
      one: '1 new message',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomJumpBack => 'Back to where you were';

  @override
  String get chatRoomMentionRoomDescription => 'Notify everyone in this room';

  @override
  String get chatRoomNextUnreadMention => 'Next unread mention';

  @override
  String chatRoomUnreadMentionCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count unread mentions',
      one: '1 unread mention',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomJumpToDate => 'Jump to date';

  @override
  String get chatRoomJumpToDateConfirm => 'Jump';

  @override
  String get chatRoomJumpToDateUnsupported =>
      'Your server can\'t jump to a date';

  @override
  String get chatRoomJumpToDateFailed => 'Couldn\'t jump to that date';

  @override
  String get chatRoomManyNewMessages => 'More than 99 new messages';

  @override
  String get chatRoomLoadPreviousFailed => 'Failed to load previous messages';

  @override
  String get chatRoomLoadNewerFailed => 'Failed to load newer messages';

  @override
  String get chatRoomOpenTimelineFailed => 'Failed to open chat';

  @override
  String get chatRoomMessagesUnavailable => 'Couldn\'t load messages';

  @override
  String get chatRoomReactionFailed => 'Failed to update reaction';

  @override
  String get chatRoomVoteFailed => 'Failed to vote';

  @override
  String get chatRoomEndPollTitle => 'End poll?';

  @override
  String get chatRoomEndPollMessage =>
      'This closes the poll and prevents more votes. For hidden-result polls, results become visible after ending.';

  @override
  String get chatRoomEndPoll => 'End poll';

  @override
  String get chatRoomEndPollFailed => 'Failed to end poll';

  @override
  String get chatRoomCreatePollTitle => 'Create poll';

  @override
  String get chatRoomPollQuestion => 'Question';

  @override
  String chatRoomPollOption(int number) {
    return 'Option $number';
  }

  @override
  String get chatRoomPollRemoveOption => 'Remove option';

  @override
  String get chatRoomPollAddOption => 'Add option';

  @override
  String get chatRoomPollHideResults => 'Show results after poll ends';

  @override
  String get chatRoomPollHideResultsDescription =>
      'Votes are hidden while the poll is open';

  @override
  String get chatRoomPollCreate => 'Create';

  @override
  String get chatRoomCreatePollFailed => 'Failed to create poll';

  @override
  String get chatRoomMicrophonePermissionRequired =>
      'Microphone permission is required to record audio.';

  @override
  String get chatRoomStartRecordingFailed => 'Failed to start recording';

  @override
  String get chatRoomRecordingTooShort => 'Recording was too short.';

  @override
  String get chatRoomContinueRecordingFailed =>
      'Could not add to the recording';

  @override
  String get chatRoomSendRecordingFailed => 'Failed to send recording';

  @override
  String get chatRoomSendMessageFailed => 'Failed to send message';

  @override
  String get chatRoomEditMessageFailed => 'Failed to edit message';

  @override
  String chatRoomReplyTargetAnnouncement(String sender, String preview) {
    return 'Replying to $sender: $preview';
  }

  @override
  String chatRoomMessagesCopied(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Messages copied',
      one: 'Message copied',
    );
    return '$_temp0';
  }

  @override
  String chatRoomMessagesDeleted(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count messages deleted',
      one: 'Message deleted',
    );
    return '$_temp0';
  }

  @override
  String chatRoomMessagesDeleteFailed(int total, int failures) {
    String _temp0 = intl.Intl.pluralLogic(
      total,
      locale: localeName,
      other: 'Couldn\'t delete $failures of $total messages',
      one: 'Couldn\'t delete the message',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomSendStickerFailed => 'Failed to send sticker';

  @override
  String get chatRoomSendImageFailed => 'Failed to send image';

  @override
  String get chatRoomSelectFileFailed => 'Could not select file';

  @override
  String get chatRoomSavedToGallery => 'Saved to gallery';

  @override
  String get chatRoomSaveImageFailed => 'Could not save image';

  @override
  String chatRoomSavedToPath(String path) {
    return 'Saved to $path';
  }

  @override
  String get chatRoomMarkAsReadFailed => 'Could not mark chat as read';

  @override
  String get chatRoomUndecryptableTitle => 'Some messages cannot be decrypted';

  @override
  String get chatRoomKeyBackupUnavailable =>
      'Key backup isn\'t available on this device. Verify it with another session or enter your recovery key.';

  @override
  String get chatRoomKeysNotInBackup =>
      'The keys for some messages aren\'t in your key backup.';

  @override
  String get chatRoomKeyDownloadFailed =>
      'Couldn\'t download keys from key backup';

  @override
  String get chatRoomDismiss => 'Dismiss';

  @override
  String chatRoomSenderPreview(String sender, String preview) {
    return '$sender: $preview';
  }

  @override
  String get chatHeaderRoomDetails => 'Room details';

  @override
  String get chatHeaderViewProfile => 'View profile';

  @override
  String get chatHeaderLeavingRoom => 'Leaving room…';

  @override
  String get chatHeaderLeaveRoom => 'Leave room';

  @override
  String get chatHeaderCloseThread => 'Close thread';

  @override
  String get chatHeaderThreadTitle => 'Thread';

  @override
  String get messageListNewMessages => 'New messages';

  @override
  String get messageListToday => 'Today';

  @override
  String messageListTypingOne(String name) {
    return '$name is typing';
  }

  @override
  String messageListTypingTwo(String first, String second) {
    return '$first and $second are typing';
  }

  @override
  String messageListTypingMany(int count, String first, String second) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$first, $second, and $count more are typing',
      one: '$first, $second, and 1 more are typing',
    );
    return '$_temp0';
  }

  @override
  String get messageListBeginningOfRoom => 'Beginning of room';

  @override
  String get messageListBeginningOfThread => 'Beginning of thread';

  @override
  String get messageListLoadEarlierFailed => 'Couldn\'t load earlier messages';

  @override
  String get messageSearchTitle => 'Search messages';

  @override
  String get messageSearchFailed => 'Message search failed';

  @override
  String get messageSearchClear => 'Clear search';

  @override
  String get messageSearchRange => 'Search range';

  @override
  String messageSearchLookBack(String range) {
    return 'Look back: $range';
  }

  @override
  String messageSearchMessageCount(String count) {
    return '$count messages';
  }

  @override
  String get messageSearchNoResults => 'No messages found';

  @override
  String get messageSearchServerNoResultsHint =>
      'The server found no messages. Some servers cannot search Chinese, Japanese or Korean text.';

  @override
  String get messageSearchOnDevice => 'Search on this device';

  @override
  String get messageSearchIndexScope =>
      'Only messages decrypted on this device are searched';

  @override
  String messageSearchIndexBackfilling(String date) {
    return 'Indexed back to $date, fetching older messages';
  }

  @override
  String messageSearchIndexedBackTo(String date) {
    return 'Indexed back to $date';
  }

  @override
  String get messageSearchOlderHistory => 'Search older history';

  @override
  String get globalSearchTitle => 'Search all messages';

  @override
  String get globalSearchHint =>
      'Type a keyword to search the messages of all your rooms';

  @override
  String get globalSearchIndexScope =>
      'Encrypted rooms: only messages decrypted on this device are searched';

  @override
  String get globalSearchEncryptedSkipped =>
      'Encrypted rooms were not searched: their index cannot look for this';

  @override
  String get globalSearchStoredScope =>
      'Other rooms: only messages loaded on this device are searched';

  @override
  String get messageSearchContinue => 'Continue searching';

  @override
  String get messageSearchNothingYet =>
      'Nothing found yet. The server has older messages left to search.';

  @override
  String get messageSearchFilterSender => 'Sender';

  @override
  String get messageSearchFilterDate => 'Date';

  @override
  String get messageSearchFilterType => 'Type';

  @override
  String get messageSearchFilterRemove => 'Remove filter';

  @override
  String get messageSearchClearFilters => 'Clear filters';

  @override
  String messageSearchFilterSummary(String first, int more) {
    return '$first +$more';
  }

  @override
  String get messageSearchKindText => 'Text';

  @override
  String get messageSearchKindImage => 'Images';

  @override
  String get messageSearchKindVideo => 'Videos';

  @override
  String get messageSearchKindFile => 'Files';

  @override
  String get messageSearchKindVoice => 'Voice messages';

  @override
  String get messageSearchSenderPickerTitle => 'Filter by sender';

  @override
  String get messageSearchSenderPickerSearch => 'Search members';

  @override
  String get messageSearchSenderPickerEmpty => 'No members found';

  @override
  String get messageSearchSenderPickerFailed => 'Couldn\'t load the members';

  @override
  String get messageSearchSenderPickerApply => 'Apply';

  @override
  String get messageSearchSenderPickerSearchPeople =>
      'Search by name or user ID';

  @override
  String get messageSearchSenderPickerNoPeople => 'No one found';

  @override
  String get messageSearchOnlyThisSender => 'Only messages from this person';

  @override
  String get messageSearchHint =>
      'Type a keyword, or filter by sender, date or type';

  @override
  String get messageSearchResultUnavailable =>
      'This message is no longer available';

  @override
  String messageSearchVideoWithDuration(String duration) {
    return 'Video · $duration';
  }

  @override
  String messageSearchVideoWithName(String fileName) {
    return 'Video: $fileName';
  }

  @override
  String get selectionExit => 'Exit selection';

  @override
  String selectionCount(int count) {
    return '$count selected';
  }

  @override
  String get selectionCopyText => 'Copy text';

  @override
  String get selectionForward => 'Forward';

  @override
  String get selectionCannotForward =>
      'Some selected messages can\'t be forwarded';

  @override
  String get selectionCannotDelete =>
      'You can\'t delete some selected messages';

  @override
  String get pinnedMessagesTitle => 'Pinned messages';

  @override
  String pinnedMessagesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count pinned messages',
      one: '1 pinned message',
    );
    return '$_temp0';
  }

  @override
  String get pinnedMessagesEmptyTitle => 'No pinned messages';

  @override
  String get pinnedMessagesEmptyDetail =>
      'Pin important messages from their menu so everyone in the room can find them here.';

  @override
  String get pinnedMessageFallbackTitle => 'Pinned message';

  @override
  String pinnedMessageDateTime(String date, String time) {
    return '$date $time';
  }

  @override
  String get pinnedUnpin => 'Unpin';

  @override
  String pinnedBannerTitle(int position, int total) {
    return 'Pinned message $position of $total';
  }

  @override
  String get pinnedViewAll => 'View all';

  @override
  String get pinnedMessageDeleted => 'Message deleted';

  @override
  String get pinnedMessageLoading => 'Loading message…';

  @override
  String get pinnedMessageUnavailable => 'Message unavailable';

  @override
  String threadReplyCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count replies',
      one: '1 reply',
    );
    return '$_temp0';
  }

  @override
  String threadOpenSemantics(String replies) {
    return 'Open thread, $replies';
  }

  @override
  String get threadListTitle => 'Threads';

  @override
  String get threadListRefresh => 'Refresh';

  @override
  String get threadListLoadFailed => 'Could not load threads';

  @override
  String get threadListEmptyTitle => 'No threads yet';

  @override
  String get threadListEmptyDetail =>
      'Start one with \"Reply in thread\" from the menu of any message.';

  @override
  String get verificationFailedTitle => 'Verification failed';

  @override
  String get verificationCancelledTitle => 'Verification cancelled';

  @override
  String get verificationCancelledByYou => 'You cancelled the verification.';

  @override
  String verificationCancelledByOther(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device',
      'other': '$userId',
    });
    return '$_temp0 cancelled the verification.';
  }

  @override
  String get verificationEmojiMismatchByYou =>
      'You reported that the emoji didn\'t match. The session was not verified.';

  @override
  String verificationEmojiMismatchByOther(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device',
      'other': '$userId',
    });
    return '$_temp0 reported that the emoji didn\'t match. The session was not verified.';
  }

  @override
  String get verificationTimedOut => 'The verification timed out.';

  @override
  String get verificationAnsweredElsewhere =>
      'The request was answered on another device.';

  @override
  String get verificationKeyMismatch =>
      'The keys didn\'t match. Someone may be interfering with the verification.';

  @override
  String get verificationUserMismatch =>
      'The verified user did not match the expected user.';

  @override
  String verificationUnsupportedMethodOffered(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device',
      'other': '$userId',
    });
    return '$_temp0 offered a verification method this app does not support.';
  }

  @override
  String verificationEmojiUnsupported(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'The app on your other device',
      'other': '$userId\'s app',
    });
    return '$_temp0 does not support emoji verification.';
  }

  @override
  String verificationUnexpectedMessageReceived(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'your other device',
      'other': '$userId',
    });
    return 'This app received an unexpected message from $_temp0. ($reason)';
  }

  @override
  String verificationOtherAppUnexpectedMessage(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'The app on your other device',
      'other': '$userId\'s app',
    });
    return '$_temp0 received an unexpected message. ($reason)';
  }

  @override
  String verificationCancelledWithReason(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device',
      'other': '$userId',
    });
    return '$_temp0 cancelled: $reason';
  }

  @override
  String get accentColorRed => 'Red';

  @override
  String get accentColorRose => 'Rose';

  @override
  String get accentColorPink => 'Pink';

  @override
  String get accentColorPurple => 'Purple';

  @override
  String get accentColorViolet => 'Violet';

  @override
  String get accentColorIndigo => 'Indigo';

  @override
  String get accentColorBlue => 'Blue';

  @override
  String get accentColorSky => 'Sky';

  @override
  String get accentColorCyan => 'Cyan';

  @override
  String get accentColorTeal => 'Teal';

  @override
  String get accentColorGreen => 'Green';

  @override
  String get accentColorLime => 'Lime';

  @override
  String get accentColorAmber => 'Amber';

  @override
  String get accentColorOrange => 'Orange';

  @override
  String get accentColorDeepOrange => 'Deep orange';

  @override
  String get accentColorSlate => 'Slate';

  @override
  String accentColorSemanticLabel(String color) {
    return '$color accent color';
  }

  @override
  String get settingsPushProviderDisabled => 'Disabled';

  @override
  String get settingsTitle => 'Settings';

  @override
  String get settingsAccountGroup => 'Account';

  @override
  String get settingsProfile => 'Profile';

  @override
  String get settingsChangesNotSaved => 'Changes not saved yet';

  @override
  String get settingsAccount => 'Account';

  @override
  String get settingsManageAccount => 'Manage account';

  @override
  String get settingsDevices => 'Devices';

  @override
  String get settingsEncryption => 'Encryption';

  @override
  String get settingsIgnoredUsers => 'Blocked users';

  @override
  String get settingsAppGroup => 'App';

  @override
  String get settingsExperimentalGroup => 'Experimental features';

  @override
  String get settingsCalls => 'Voice and video calls';

  @override
  String get settingsCallsDescription =>
      'Experimental, may not work reliably. While off, calls don\'t ring and there are no call buttons';

  @override
  String get settingsGeneral => 'General';

  @override
  String get settingsNotifications => 'Notifications';

  @override
  String get settingsAbout => 'About';

  @override
  String get aboutVersion => 'Version';

  @override
  String get aboutLicenses => 'Open source licenses';

  @override
  String get aboutPrivacyPolicy => 'Privacy policy';

  @override
  String get licensesSounds => 'Sounds';

  @override
  String get licensesDartPackages => 'Flutter and Dart packages';

  @override
  String get licensesRustCrates => 'Rust crates';

  @override
  String licensesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count licenses',
      one: '1 license',
    );
    return '$_temp0';
  }

  @override
  String get settingsLogout => 'Logout';

  @override
  String get settingsLogoutConfirmation =>
      'Are you sure you want to logout? Your local chat history will be cleared.';

  @override
  String get settingsLogoutFailed => 'Logout failed';

  @override
  String get accountsTitle => 'Accounts';

  @override
  String get accountsSwitch => 'Switch account';

  @override
  String get accountsSwitchOthersUnread =>
      'Switch account, other accounts have unread messages';

  @override
  String get accountsOtherAccounts => 'Other accounts';

  @override
  String get accountsSignedIn => 'Signed-in accounts';

  @override
  String get accountsAddAccount => 'Add account';

  @override
  String get accountsAddAccountSubtitle => 'Sign in to another Matrix account';

  @override
  String get accountsManage => 'Account settings';

  @override
  String get accountsSwitching => 'Switching account';

  @override
  String get startupFailed => 'Meteor could not start';

  @override
  String get accountsSwitchFailed => 'Could not switch account';

  @override
  String get accountsNeedsSignIn => 'Needs to sign in again';

  @override
  String get accountsSignInAgain => 'Sign in again';

  @override
  String loginWrongAccount(String userId) {
    return 'This is a different account. Sign in as $userId.';
  }

  @override
  String accountsSignInAgainSubtitle(String userId) {
    return 'Sign in again as $userId';
  }

  @override
  String get accountsRemove => 'Remove account';

  @override
  String accountsRemoveConfirmation(String userId) {
    return 'Remove $userId from this device? Its local chat history and encryption keys on this device will be deleted. Encrypted messages stay readable only if their keys are in your key backup.';
  }

  @override
  String get accountsRemoveFailed => 'Could not remove account';

  @override
  String settingsLogoutConfirmationSwitch(String userId, String nextUserId) {
    return 'Sign out of $userId? Its local chat history will be cleared, and Meteor switches to $nextUserId.';
  }

  @override
  String get settingsEnableNotifications => 'Enable notifications';

  @override
  String get settingsEnableNotificationsDescription =>
      'Show system notifications for new messages';

  @override
  String get settingsWhenToNotify => 'When to notify';

  @override
  String get settingsNotifyInForeground => 'Notify while using the app';

  @override
  String get settingsNotifyInForegroundDescription =>
      'Also notify for rooms you are not currently viewing';

  @override
  String get settingsMentionsOnly => 'Mentions only on this device';

  @override
  String get settingsMentionsOnlyDescription =>
      'This device notifies only for messages that mention you, whatever the rules above say';

  @override
  String get settingsChatSounds => 'Chat sounds';

  @override
  String get settingsChatSoundsDescription =>
      'Play a short sound in the open chat when a message you sent is delivered or someone else\'s arrives';

  @override
  String get settingsFullScreenCalls => 'Show calls on the full screen';

  @override
  String get settingsFullScreenCallsDescription =>
      'Android shows incoming calls only as a notification for now. Allow Meteor to use full screen notifications to see calls over the lock screen.';

  @override
  String get settingsPushProviderDisabledDescription =>
      'Notifications only while Meteor is running';

  @override
  String get settingsPushProviderFcmDescription =>
      'Deliver notifications through Google/Apple push services while Meteor is closed';

  @override
  String get settingsPushService => 'Push service';

  @override
  String get settingsPushUnavailable =>
      'Push delivery is not available in this build of Meteor.';

  @override
  String get settingsPushProviderUnifiedPushDescription =>
      'Deliver notifications through a UnifiedPush distributor app while Meteor is closed';

  @override
  String get settingsPushProviderUnifiedPushLinuxDescription =>
      'While Meteor is closed, a UnifiedPush distributor delivers notifications; while it runs, Meteor gets them itself';

  @override
  String get settingsUnifiedPushNoDistributor =>
      'Install a UnifiedPush distributor, such as ntfy, to receive notifications this way.';

  @override
  String get settingsUnifiedPushLookAgain => 'Look again';

  @override
  String get settingsUnifiedPushChoose =>
      'Choose the app that delivers notifications.';

  @override
  String get settingsUnifiedPushDistributor => 'Distributor';

  @override
  String settingsUnifiedPushRegistering(String distributor) {
    return 'Waiting for $distributor…';
  }

  @override
  String settingsUnifiedPushRegistered(String distributor) {
    return 'Notifications come through $distributor.';
  }

  @override
  String settingsUnifiedPushFailed(String distributor) {
    return '$distributor could not set up notifications for Meteor.';
  }

  @override
  String settingsUnifiedPushFailedNetwork(String distributor) {
    return '$distributor could not reach its server.';
  }

  @override
  String settingsUnifiedPushFailedActionRequired(String distributor) {
    return 'Open $distributor to finish setting it up.';
  }

  @override
  String get settingsUnifiedPushUnavailable =>
      'Meteor can\'t reach the distributors on this device right now.';

  @override
  String get settingsUnifiedPushEnded =>
      'The distributor ended Meteor\'s registration. Choose a distributor to receive notifications again.';

  @override
  String settingsUnifiedPushFailedUnreachable(String distributor) {
    return '$distributor isn\'t running. Meteor registers as soon as it starts.';
  }

  @override
  String get settingsUnifiedPushFailedNameTaken =>
      'Another program holds Meteor\'s name on the session bus, so distributors can\'t reach Meteor.';

  @override
  String get settingsTheme => 'Theme';

  @override
  String get settingsThemeSystem => 'System';

  @override
  String get settingsThemeLight => 'Light';

  @override
  String get settingsThemeDark => 'Dark';

  @override
  String get settingsPureBackground => 'Pure background';

  @override
  String get settingsPureBackgroundDescription =>
      'Use white or black instead of a tinted background';

  @override
  String get settingsAccentColor => 'Accent color';

  @override
  String get settingsFollowSystemAccentColor => 'Follow system colors';

  @override
  String get settingsFollowSystemAccentColorDescription =>
      'Use the accent color from your wallpaper or system settings';

  @override
  String get settingsChat => 'Chat';

  @override
  String get settingsTreatMessagesAsMarkdown => 'Treat messages as Markdown';

  @override
  String get settingsTreatMessagesAsMarkdownDescription =>
      'Format **bold**, _italic_, `code` and more when sending';

  @override
  String get settingsShowDeletedMessages => 'Show deleted messages';

  @override
  String get settingsShowDeletedMessagesDescription =>
      'Leave a note in the chat where a message was deleted';

  @override
  String get settingsAnimateMessageDeletion => 'Animate deleted messages';

  @override
  String get settingsAnimateMessageDeletionDescription =>
      'Deleted messages crumble away instead of vanishing at once';

  @override
  String get settingsUseServerMessageSearch => 'Search messages on the server';

  @override
  String get settingsUseServerMessageSearchDescription =>
      'Search all history of unencrypted rooms on the homeserver. Some servers cannot search Chinese, Japanese or Korean text; turn this off to search the history loaded on this device instead';

  @override
  String get settingsAutoplayAnimations => 'Autoplay animations';

  @override
  String get settingsAutoplayAnimationsDescription =>
      'GIFs, animated images and short videos loop muted in the timeline';

  @override
  String get messageAnimationPlay => 'Play animation';

  @override
  String get settingsHideUnknownEvents => 'Hide unknown events';

  @override
  String get settingsHideUnknownEventsDescription =>
      'Leave out messages of types Meteor does not know instead of showing their text';

  @override
  String get settingsVoiceMessages => 'Voice messages';

  @override
  String get settingsPlayVoiceMessagesInSequence =>
      'Play voice messages in a row';

  @override
  String get settingsPlayVoiceMessagesInSequenceDescription =>
      'When one ends, play the next voice message in the chat you have not heard yet';

  @override
  String get settingsKeepVoicePlaying => 'Keep playing after leaving the chat';

  @override
  String get settingsKeepVoicePlayingDescription =>
      'A player bar on top pauses, closes or leads back to the message';

  @override
  String get settingsVoicePlaybackSpeed => 'Playback speed';

  @override
  String get settingsVoicePlaybackSpeedDescription =>
      'For voice and audio messages';

  @override
  String get voicePlayerPlay => 'Play';

  @override
  String get voicePlayerPause => 'Pause';

  @override
  String get voicePlayerClose => 'Close player';

  @override
  String get voicePlayerSpeed => 'Change playback speed';

  @override
  String get voicePlayerShowMessage => 'Show message';

  @override
  String get settingsPrivacy => 'Privacy';

  @override
  String get settingsShareOnlineStatus => 'Share online status';

  @override
  String get settingsShareOnlineStatusDescription =>
      'Let people see when you are online or idle. When off, you appear offline';

  @override
  String get settingsSendReadReceipts => 'Send read receipts';

  @override
  String get settingsSendReadReceiptsDescription =>
      'Let people see which messages you have read. When off, only your own devices learn where you stopped reading';

  @override
  String get settingsSendTypingNotifications => 'Send typing notifications';

  @override
  String get settingsSendTypingNotificationsDescription =>
      'Let people see when you are typing a message';

  @override
  String get settingsLinkPreviewsInUnencryptedRooms =>
      'Link previews in unencrypted rooms';

  @override
  String get settingsLinkPreviewsInUnencryptedRoomsDescription =>
      'Your homeserver loads the linked pages to show a card under messages';

  @override
  String get settingsLinkPreviewsInEncryptedRooms =>
      'Link previews in encrypted rooms';

  @override
  String get settingsLinkPreviewsInEncryptedRoomsDescription =>
      'Your homeserver learns the links people send you in encrypted rooms';

  @override
  String linkPreviewOpen(String title) {
    return 'Open link: $title';
  }

  @override
  String get settingsShowMoreErrorMessages => 'Show more error messages';

  @override
  String get settingsShowMoreErrorMessagesDescription =>
      'Also report background failures, with technical details';

  @override
  String get settingsWindow => 'Window';

  @override
  String get settingsUseSystemTitleBar => 'Use system title bar';

  @override
  String get settingsRestartToApply => 'Restart Meteor to apply this change';

  @override
  String get settingsUseSystemTitleBarDescription =>
      'Let the desktop draw the title bar instead of matching the app colors. Applies after restart';

  @override
  String get settingsChatFontSize => 'Chat font size';

  @override
  String get settingsChatFontSizeDescription =>
      'Multiplies the system text size in chat rooms';

  @override
  String get settingsFontPreviewTitle => 'Message preview';

  @override
  String get settingsFontPreviewText =>
      'The quick brown fox jumps over the lazy dog.';

  @override
  String get settingsFontSizeSmall => 'Small';

  @override
  String get settingsFontSizeDefault => 'Default';

  @override
  String get settingsFontSizeLarge => 'Large';

  @override
  String get settingsFontSizeReset => 'Reset';

  @override
  String get settingsIdCopied => 'ID copied to clipboard';

  @override
  String get settingsLoading => 'Loading...';

  @override
  String get settingsUnavailable => 'Unavailable';

  @override
  String get settingsAccountUnavailable => 'Account unavailable';

  @override
  String get settingsCopyId => 'Copy ID';

  @override
  String get sasCompareEmojis => 'Compare emojis';

  @override
  String get sasTheyDontMatch => 'They Don\'t Match';

  @override
  String get sasTheyMatch => 'They Match';

  @override
  String get sasAcceptOnOtherDevice =>
      'Accept the verification request on your other device.';

  @override
  String sasDevice(String deviceId) {
    return 'Device: $deviceId';
  }

  @override
  String sasUser(String userId) {
    return 'User: $userId';
  }

  @override
  String get sasWaitingForOtherDevice =>
      'Waiting for the other device to confirm.';

  @override
  String get verificationWaitingToStart =>
      'Waiting for the other side to start the emoji comparison.';

  @override
  String get verificationStartSas => 'Compare emoji';

  @override
  String get verificationQrTitle => 'Scan the QR code';

  @override
  String verificationQrScanPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Scan this code with your other device.',
      'other': 'Ask $userId to scan this code.',
    });
    return '$_temp0';
  }

  @override
  String get verificationScanTheirCode => 'Scan their code';

  @override
  String get verificationScanBack => 'Back';

  @override
  String verificationChooseMethod(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Scan the QR code your other device shows, or compare emoji.',
      'other': 'Scan the QR code $userId shows, or compare emoji.',
    });
    return '$_temp0';
  }

  @override
  String verificationScanOnly(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Scan the QR code your other device shows.',
      'other': 'Scan the QR code $userId shows.',
    });
    return '$_temp0';
  }

  @override
  String verificationScanPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Point the camera at the QR code your other device shows.',
      'other': 'Point the camera at the QR code $userId shows.',
    });
    return '$_temp0';
  }

  @override
  String get verificationScanNotACode =>
      'This is not a verification code. Scan the code the other device shows.';

  @override
  String get verificationScanOtherVerification =>
      'This code belongs to another verification. Scan the code shown now.';

  @override
  String get verificationQrCodeLabel => 'Verification QR code';

  @override
  String get verificationUseEmojiInstead => 'Compare emoji instead';

  @override
  String get verificationQrScannedTitle => 'Confirm the scan';

  @override
  String verificationQrScannedPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device scanned the code. Does it show that the verification succeeded?',
      'other':
          '$userId scanned the code. Does their device show that the verification succeeded?',
    });
    return '$_temp0';
  }

  @override
  String get verificationQrScanConfirm => 'Yes';

  @override
  String get verificationQrScanDeny => 'No';

  @override
  String verificationScanNotConfirmed(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'You said your other device did not show success.',
      'other': 'You said the device of $userId did not show success.',
    });
    return '$_temp0 The verification was cancelled.';
  }

  @override
  String get verificationDoneTitle => 'Verification complete';

  @override
  String verificationDone(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': 'Your other device is now verified.',
      'other': '$userId is now verified.',
    });
    return '$_temp0';
  }

  @override
  String get verificationWaitingTitle => 'Waiting for verification';

  @override
  String verificationRequestsTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Verification requests',
      one: 'Verification request',
    );
    return '$_temp0';
  }

  @override
  String verificationWaitingForUser(String userId) {
    return 'Waiting for $userId to accept the emoji verification request.';
  }

  @override
  String verificationIncomingRequest(String userId, String deviceId) {
    return '$userId wants to verify from device $deviceId.';
  }

  @override
  String get verificationDecline => 'Decline';

  @override
  String get verificationAccept => 'Accept';

  @override
  String get devicesTitle => 'Devices';

  @override
  String get devicesSort => 'Sort';

  @override
  String get devicesSortByName => 'Sort by name';

  @override
  String get devicesSortByLastActive => 'Sort by last active';

  @override
  String get devicesRefresh => 'Refresh';

  @override
  String get devicesThisDevice => 'This device';

  @override
  String get devicesNoOtherDevices => 'No other devices';

  @override
  String get devicesOtherDevices => 'Other devices';

  @override
  String get devicesRenameTitle => 'Rename device';

  @override
  String get devicesNameLabel => 'Device name';

  @override
  String get devicesRenamed => 'Device renamed';

  @override
  String get devicesRenameFailed => 'Could not rename device';

  @override
  String get devicesLoadFailed => 'Could not load devices';

  @override
  String get devicesLogOutFailed => 'Could not log out device';

  @override
  String get devicesStartVerificationFailed => 'Could not start verification';

  @override
  String get devicesLogOutDeviceTitle => 'Log out device';

  @override
  String devicesLogOutDeviceMessage(String device) {
    return 'Log out \"$device\"? It will need to sign in again and will lose access to encrypted messages it has not backed up.';
  }

  @override
  String get devicesLoggedOut => 'Device logged out';

  @override
  String get devicesConfirmPasswordTitle => 'Confirm your password';

  @override
  String get devicesPasswordLabel => 'Password';

  @override
  String get devicesContinue => 'Continue';

  @override
  String get devicesManageOnlineTitle => 'Manage sessions online';

  @override
  String get devicesManageOnlineNoLinkMessage =>
      'Your homeserver requires logging out devices from its account management page, but did not provide a link.';

  @override
  String get devicesManageOnlineMessage =>
      'Your homeserver requires logging out devices from its account management page.';

  @override
  String get devicesOpen => 'Open';

  @override
  String get devicesOpenAccountManagementFailed =>
      'Could not open the account management page';

  @override
  String get devicesLogOut => 'Log out';

  @override
  String get devicesLogOutCurrentMessage =>
      'Log out of this device? Your local chat history will be cleared.';

  @override
  String get devicesActiveNow => 'Active now';

  @override
  String devicesSeenFromIp(String ip) {
    return 'IP $ip';
  }

  @override
  String devicesActivityFromIp(String activity, String ip) {
    return '$activity · IP $ip';
  }

  @override
  String get devicesVerify => 'Verify';

  @override
  String get devicesOptions => 'Device options';

  @override
  String get devicesRename => 'Rename';

  @override
  String get devicesNoEncryption => 'No encryption';

  @override
  String get devicesVerified => 'Verified';

  @override
  String get devicesUnverified => 'Unverified';

  @override
  String get devicesActiveJustNow => 'Active just now';

  @override
  String devicesActiveMinutesAgo(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other: 'Active $minutes min ago',
      one: 'Active 1 min ago',
    );
    return '$_temp0';
  }

  @override
  String devicesActiveHoursAgo(int hours) {
    String _temp0 = intl.Intl.pluralLogic(
      hours,
      locale: localeName,
      other: 'Active $hours h ago',
      one: 'Active 1 h ago',
    );
    return '$_temp0';
  }

  @override
  String get devicesActiveYesterday => 'Active yesterday';

  @override
  String devicesActiveDaysAgo(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: 'Active $days days ago',
      one: 'Active 1 day ago',
    );
    return '$_temp0';
  }

  @override
  String devicesActiveOnDate(DateTime date) {
    final intl.DateFormat dateDateFormat = intl.DateFormat.yMMMd(localeName);
    final String dateString = dateDateFormat.format(date);

    return 'Active $dateString';
  }

  @override
  String get accountTitle => 'Account';

  @override
  String get accountPasswordChanged => 'Password changed';

  @override
  String get accountChangePassword => 'Change password';

  @override
  String get accountChangePasswordDescription =>
      'Your homeserver may sign out your other sessions after the password changes.';

  @override
  String get accountCurrentPassword => 'Current password';

  @override
  String get accountEnterCurrentPassword => 'Enter your current password';

  @override
  String get accountNewPassword => 'New password';

  @override
  String get accountEnterNewPassword => 'Enter a new password';

  @override
  String get accountPasswordMustDiffer =>
      'Choose a password different from the current one';

  @override
  String get accountConfirmNewPassword => 'Confirm new password';

  @override
  String get accountPasswordsDoNotMatch => 'Passwords do not match';

  @override
  String get accountPasswordTooWeak => 'The new password is too weak';

  @override
  String get accountChangePasswordFailed => 'Could not change password';

  @override
  String get accountDeactivateFailed => 'Could not deactivate account';

  @override
  String get accountChangingPassword => 'Changing...';

  @override
  String get accountDeactivate => 'Deactivate account';

  @override
  String get accountDeactivateDescription =>
      'Permanently disables your account. You will be signed out everywhere, leave all rooms, and nobody will be able to log in with this account again. This cannot be undone.';

  @override
  String get accountDeactivateDialogTitle => 'Deactivate account?';

  @override
  String get accountDeactivateDialogMessage =>
      'This permanently deactivates your account. You cannot reactivate it, and your user ID cannot be registered again.';

  @override
  String accountDeactivateTypeToConfirm(String matrixId) {
    return 'Type $matrixId to confirm.';
  }

  @override
  String get accountMatrixIdLabel => 'Matrix ID';

  @override
  String get accountPasswordLabel => 'Password';

  @override
  String get accountDeactivateConfirm => 'Deactivate';

  @override
  String get profileTitle => 'Profile';

  @override
  String get profileDisplayName => 'Display name';

  @override
  String get profileDisplayNameHint => 'How others see you';

  @override
  String get profileTipTitle => 'Make it recognisable';

  @override
  String get profileTipBody =>
      'Your profile is synced to Matrix, so friends and rooms can show your latest avatar and display name.';

  @override
  String get profileSaving => 'Saving...';

  @override
  String get profileSaveChanges => 'Save changes';

  @override
  String get profileImageTooLarge => 'Choose an image smaller than 10 MB';

  @override
  String get profileImageUnreadable => 'Could not read the selected image';

  @override
  String get profileImageUnsupported => 'Choose a JPG, PNG, GIF, or WebP image';

  @override
  String get profileImagePickerFailed => 'Could not open image picker';

  @override
  String get profileUpdateFailed => 'Could not update profile';

  @override
  String get profileLoading => 'Loading...';

  @override
  String get profileUnknownUser => 'Unknown user';

  @override
  String get profileMatrixProfile => 'Matrix profile';

  @override
  String get profileChangeAvatarSemanticLabel => 'Change profile avatar';

  @override
  String get encryptionTitle => 'Encryption';

  @override
  String get encryptionRefresh => 'Refresh';

  @override
  String get encryptionEnterRecoveryKey => 'Enter your recovery key';

  @override
  String get encryptionRecoveryKeyAccepted => 'Recovery key accepted';

  @override
  String get encryptionRecoveryKeyRejected => 'Recovery key was not accepted';

  @override
  String get encryptionRecoveryFailed =>
      'Could not recover with the recovery key';

  @override
  String get encryptionStatusFailed => 'Could not load encryption status';

  @override
  String get encryptionEnableBackupFailed => 'Could not enable backup';

  @override
  String get encryptionResetBackupFailed => 'Could not reset backup';

  @override
  String get encryptionEnableBackup => 'Enable backup';

  @override
  String get encryptionEnableBackupMessage =>
      'Create a recovery key for this account.';

  @override
  String get encryptionEnablingBackup => 'Generating encrypted backup...';

  @override
  String get encryptionSaveRecoveryKey =>
      'Save this recovery key now. It will not be shown again.';

  @override
  String get encryptionResetBackup => 'Reset backup';

  @override
  String get encryptionResetBackupMessage =>
      'Replace your current backup and create a new recovery key.';

  @override
  String get encryptionResettingBackup => 'Resetting encrypted backup...';

  @override
  String get encryptionSaveNewRecoveryKey =>
      'Save this new recovery key now. It will not be shown again.';

  @override
  String get encryptionCopyKey => 'Copy key';

  @override
  String get encryptionRecoveryKeySaved => 'I\'ve saved it';

  @override
  String get encryptionShowRecoveryKey => 'Show recovery key';

  @override
  String get encryptionHideRecoveryKey => 'Hide recovery key';

  @override
  String get encryptionBackup => 'Backup';

  @override
  String get encryptionBackupEnabledDescription =>
      'Backup is enabled for this account.';

  @override
  String get encryptionBackupDisabledDescription =>
      'Create a recovery key for new devices.';

  @override
  String get encryptionBackupEnabled => 'Backup enabled';

  @override
  String get encryptionBackupMissingKey =>
      'This device doesn\'t have the backup key yet';

  @override
  String get encryptionBackupMissingKeyDescription =>
      'Your account already has a key backup. A verified device that is online shares the key automatically, or you can enter your recovery key below.';

  @override
  String get encryptionBackupMissingKeyUnverifiedDescription =>
      'Your account already has a key backup. Verify this device with another device, or enter your recovery key below.';

  @override
  String get encryptionBackupStateUnknown =>
      'Couldn\'t check your key backup. Refresh to try again.';

  @override
  String get encryptionRestoreBackup => 'Restore';

  @override
  String get encryptionRestoreBackupWithRecoveryKey =>
      'Restore with recovery key';

  @override
  String get encryptionRestoreBackupWithRecoveryKeyDescription =>
      'Enter the recovery key of your backup. If it\'s lost, you can start over under Danger zone.';

  @override
  String get encryptionRestoreSecretsWithRecoveryKeyDescription =>
      'This device is missing some of your account\'s encryption keys. Enter your recovery key to restore them.';

  @override
  String get encryptionDeviceVerified => 'This device is verified';

  @override
  String get encryptionDeviceUnverified => 'This device is unverified';

  @override
  String encryptionRecoveryState(String state) {
    String _temp0 = intl.Intl.selectLogic(state, {
      'enabled': 'enabled',
      'disabled': 'disabled',
      'incomplete': 'incomplete',
      'other': 'unknown',
    });
    return 'Recovery: $_temp0';
  }

  @override
  String get encryptionVerifyWithRecoveryKey => 'Verify with recovery key';

  @override
  String get encryptionVerifyWithRecoveryKeyDescription =>
      'Enter your recovery key to verify this device.';

  @override
  String get encryptionRecoveryKey => 'Recovery key';

  @override
  String get encryptionVerify => 'Verify';

  @override
  String get encryptionVerifyWithAnotherDevice => 'Verify with another device';

  @override
  String get encryptionVerifyWithAnotherDeviceDescription =>
      'Compare emojis with one of your other sessions to verify this device, and manage all your sessions from the Devices page.';

  @override
  String get encryptionDevices => 'Devices';

  @override
  String encryptionUnverifiedDevices(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count unverified devices',
      one: '1 unverified device',
    );
    return '$_temp0';
  }

  @override
  String get encryptionAllDevicesVerified => 'All other devices are verified';

  @override
  String get encryptionDangerZone => 'Danger zone';

  @override
  String get encryptionResetIdentity => 'Reset encryption identity';

  @override
  String get encryptionResetIdentityDescription =>
      'Start over with new encryption keys when messages can no longer be decrypted or your recovery key is lost.';

  @override
  String get encryptionResetIdentityTitle => 'Reset encryption identity?';

  @override
  String get encryptionResetIdentityMessage =>
      'Only do this if you can no longer use your other verified devices or recovery key, or new messages cannot be decrypted.';

  @override
  String get encryptionResetIdentityConsequenceContacts =>
      'Your contacts will see that your identity changed and will need to verify you again.';

  @override
  String get encryptionResetIdentityConsequenceDevices =>
      'Your other devices will need to be verified again.';

  @override
  String get encryptionResetIdentityConsequenceBackup =>
      'Your key backup will be deleted. Past messages whose keys are only in the backup, not on this device, can no longer be decrypted.';

  @override
  String get encryptionResetIdentityConsequenceLocalKeys =>
      'Keys already on this device are kept.';

  @override
  String get encryptionResetIdentityUnderstand =>
      'I understand the consequences';

  @override
  String get encryptionResetIdentityConfirm => 'Reset';

  @override
  String get encryptionResettingIdentity => 'Resetting encryption identity...';

  @override
  String get encryptionResetIdentityPasswordTitle => 'Confirm your password';

  @override
  String get encryptionResetIdentityPasswordMessage =>
      'Enter your account password to upload your new encryption identity.';

  @override
  String get encryptionResetIdentityPasswordLabel => 'Password';

  @override
  String get encryptionResetIdentityWrongPassword =>
      'Incorrect password. Try again.';

  @override
  String get encryptionResetIdentityApprovalTitle => 'Approve in your browser';

  @override
  String get encryptionResetIdentityApprovalMessage =>
      'Open your account page in the browser and approve the reset there. This continues by itself once you have approved it.';

  @override
  String get encryptionResetIdentityApprovalSite => 'Account page site';

  @override
  String get encryptionResetIdentityOpenBrowser => 'Open in browser';

  @override
  String get encryptionResetIdentityOpenBrowserFailed =>
      'Could not open the browser.';

  @override
  String get encryptionResetIdentityApprovalLinkInvalid =>
      'The homeserver sent an approval link that is not a secure HTTPS address, so it was not opened.';

  @override
  String get encryptionResetIdentityApproved => 'I\'ve approved';

  @override
  String get encryptionResetIdentityDoneTitle => 'Encryption identity reset';

  @override
  String get encryptionResetIdentityDoneMessage =>
      'Set up a new recovery key so you can verify new devices and restore your messages. Your old recovery key no longer works.';

  @override
  String get encryptionResetIdentitySetUpRecovery => 'Set up recovery key';

  @override
  String get encryptionResetIdentityLater => 'Later';

  @override
  String get encryptionResetIdentityFailed =>
      'Could not reset the encryption identity';

  @override
  String get encryptionResetIdentityRetryHint =>
      'It is safe to try again: starting over repairs a reset that stopped halfway.';

  @override
  String get encryptionRecoveryKeyCopiedLabel => 'Copied';

  @override
  String get ignoredUsersUnblocked => 'User unblocked';

  @override
  String get ignoredUsersUnblockFailed => 'Could not unblock user';

  @override
  String get ignoredUsersTitle => 'Blocked users';

  @override
  String get ignoredUsersLoadFailed => 'Could not load blocked users';

  @override
  String get ignoredUsersRefresh => 'Refresh';

  @override
  String get ignoredUsersEmpty => 'No blocked users';

  @override
  String get ignoredUsersEmptyDescription =>
      'Users you block from their profile will appear here.';

  @override
  String get ignoredUsersUnblock => 'Unblock';

  @override
  String get roomListNewChat => 'New Chat';

  @override
  String roomListNewChatTooltip(String shortcut) {
    return 'New Chat ($shortcut)';
  }

  @override
  String get roomListChats => 'Chats';

  @override
  String get roomListSpaces => 'Spaces';

  @override
  String get roomListAcceptInviteFailed => 'Failed to accept invite';

  @override
  String get roomListRejectInviteFailed => 'Failed to reject invite';

  @override
  String get roomListLeaveRoomTitle => 'Leave room?';

  @override
  String roomListLeaveRoomMessage(String roomName) {
    return 'You will stop receiving messages from $roomName.';
  }

  @override
  String get roomListLeave => 'Leave';

  @override
  String get roomListLeaveRoomFailed => 'Failed to leave room';

  @override
  String get roomListPinFailed => 'Failed to update pinned room';

  @override
  String get roomListReorderFailed => 'Failed to reorder pinned rooms';

  @override
  String get roomListDirectFlagFailed => 'Failed to update direct message flag';

  @override
  String get roomListDiscover => 'Discover';

  @override
  String get roomListDiscoverSubtitle => 'Find and join public rooms';

  @override
  String get roomListDirectChat => 'Direct Chat';

  @override
  String get roomListDirectChatSubtitle => 'Start a private conversation';

  @override
  String get roomListNewRoom => 'New Room';

  @override
  String get roomListNewRoomSubtitle => 'Create a new group space';

  @override
  String get roomListSelectRoomTitle => 'Select a room';

  @override
  String get roomListSelectRoomMessage =>
      'Choose a conversation from the room list to preview the chat here.';

  @override
  String get roomListEmptyTitle => 'No chats yet';

  @override
  String get roomListEmptyMessage => 'Join a room to start chatting';

  @override
  String get roomListNoResults => 'No rooms found';

  @override
  String roomListNoResultsForQuery(String query) {
    return 'No rooms match “$query”';
  }

  @override
  String roomListSearchMessages(String query) {
    return 'Search messages for “$query”';
  }

  @override
  String get roomListNoResultsHint => 'Try a different room name.';

  @override
  String get roomSearchHint => 'Search rooms';

  @override
  String get roomSearchClear => 'Clear search';

  @override
  String get roomTileInvitedYou => 'Invited you to this room';

  @override
  String get roomTileAcceptInvite => 'Accept';

  @override
  String get roomTileRejectInvite => 'Reject';

  @override
  String get roomTileDeclineAndBlock => 'Decline and block';

  @override
  String declineInviteTitle(String roomName) {
    return 'Decline the invite to $roomName?';
  }

  @override
  String declineInviteBlock(String name) {
    return 'Block $name';
  }

  @override
  String get roomTilePin => 'Pin';

  @override
  String get roomTileUnpin => 'Unpin';

  @override
  String get roomTilePinning => 'Pinning…';

  @override
  String get roomTileUnpinning => 'Unpinning…';

  @override
  String get roomTileMarkDirect => 'Mark as DM';

  @override
  String get roomTileUnmarkDirect => 'Unmark as DM';

  @override
  String get roomTileMarkingDirect => 'Marking as DM…';

  @override
  String get roomTileUnmarkingDirect => 'Unmarking as DM…';

  @override
  String get roomTileLeaveRoom => 'Leave room';

  @override
  String get roomTileLeavingRoom => 'Leaving room…';

  @override
  String roomTileSenderPrefix(String sender) {
    return '$sender: ';
  }

  @override
  String get roomTileSenderYou => 'You';

  @override
  String get syncConnectingTitle => 'Connecting…';

  @override
  String get syncUpdatingTitle => 'Updating…';

  @override
  String get syncNotSyncing => 'Not syncing';

  @override
  String get syncShowDetails => 'Show sync details';

  @override
  String syncNextAttemptIn(int seconds) {
    return 'Next attempt in ${seconds}s';
  }

  @override
  String get syncRetrying => 'Retrying…';

  @override
  String get syncNotSyncingSummary =>
      'Meteor cannot sync with this homeserver.';

  @override
  String get syncUpdatingDetailsTitle => 'Updating';

  @override
  String get syncUpdatingSummary =>
      'Fetching the latest changes from your homeserver.';

  @override
  String get syncConnectingDetailsTitle => 'Connecting';

  @override
  String get syncConnectingSummary =>
      'Your chats may be out of date until Meteor reconnects. It keeps trying automatically.';

  @override
  String get syncCheckAgain => 'Check again';

  @override
  String get syncRetryNow => 'Retry now';

  @override
  String spaceMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String spaceRoomCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count rooms',
      one: '1 room',
    );
    return '$_temp0';
  }

  @override
  String get spaceFactSeparator => ' · ';

  @override
  String get spaceRoomFactSpace => 'Space';

  @override
  String get spaceRoomFactSuggested => 'Suggested';

  @override
  String get spaceRoomAcceptInvite => 'Accept';

  @override
  String get spaceRoomRequested => 'Requested';

  @override
  String get spaceRoomBanned => 'Banned';

  @override
  String get spaceRoomJoin => 'Join';

  @override
  String get spaceRoomAskToJoin => 'Ask to join';

  @override
  String get spaceRoomInviteOnly => 'Invite only';

  @override
  String get spaceJoinSpace => 'Join space';

  @override
  String get spaceAskToJoinSpace => 'Ask to join space';

  @override
  String get spaceDeclineInvite => 'Decline';

  @override
  String get spaceMembers => 'Members';

  @override
  String get spaceLeave => 'Leave space';

  @override
  String get spaceJoinRulePublic => 'Public';

  @override
  String get spaceJoinRuleInvite => 'Invite only';

  @override
  String get spaceJoinRuleKnock => 'Ask to join';

  @override
  String get spaceJoinRuleRestricted => 'Space members';

  @override
  String get spaceJoinRuleKnockRestricted => 'Space members or ask';

  @override
  String get spaceJoinRuleUnknown => 'Unknown access';

  @override
  String get spaceKindPublic => 'Public space';

  @override
  String get spaceKindInvite => 'Invite-only space';

  @override
  String get spaceKindKnock => 'Ask-to-join space';

  @override
  String get spaceKindRestricted => 'Space for space members';

  @override
  String get spaceKindKnockRestricted =>
      'Space for space members or by request';

  @override
  String get spaceKindUnknown => 'Space with unknown access';

  @override
  String spaceLeaveTitle(String spaceName) {
    return 'Leave $spaceName?';
  }

  @override
  String get spaceLeaveLastAdminWarning =>
      'You\'re the only admin of this space. Nobody will be able to manage it after you leave.';

  @override
  String get spaceLeaveNoRoomsMessage =>
      'You\'ll stop seeing this space and its rooms you haven\'t joined.';

  @override
  String spaceLeaveWithRooms(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Leave space and $count rooms',
      one: 'Leave space and 1 room',
      zero: 'Leave space',
    );
    return '$_temp0';
  }

  @override
  String get spaceLeaveAlsoLeaveRooms => 'Also leave these rooms:';

  @override
  String get spaceLeavePreviewFailed =>
      'Could not load the rooms of this space';

  @override
  String get spaceLeaveFailed => 'Could not leave the space';

  @override
  String get spaceSelectAll => 'Select all';

  @override
  String get spaceDeselectAll => 'Deselect all';

  @override
  String get spaceLastAdmin => 'You\'re the only admin';

  @override
  String spaceAskedToJoin(String roomName) {
    return 'Asked to join $roomName';
  }

  @override
  String spaceJoinRoomFailed(String roomName) {
    return 'Could not join $roomName';
  }

  @override
  String spaceLeft(String spaceName) {
    return 'Left $spaceName';
  }

  @override
  String get spaceInfo => 'Space info';

  @override
  String get spaceNoRooms => 'This space has no rooms yet';

  @override
  String get spacesSettingsTooltip => 'Settings';

  @override
  String get spacesInvites => 'Invites';

  @override
  String get spacesYourSpaces => 'Your spaces';

  @override
  String get spacesInvitedYou => 'Invited you to join this space';

  @override
  String get spacesEmptyTitle => 'No spaces yet';

  @override
  String get spacesEmptyMessage =>
      'Spaces group rooms and people. Spaces you join or are invited to appear here.';

  @override
  String get discoverTitle => 'Discover';

  @override
  String get discoverServerHint => 'e.g. matrix.org';

  @override
  String get discoverCurrentServer => 'Current server';

  @override
  String get discoverJoin => 'Join';

  @override
  String get directChatTitle => 'New Direct Chat';

  @override
  String get directChatSearchHint => '@user:example.com or display name';

  @override
  String get directChatSearchPrompt =>
      'Search by Matrix ID or display name to start a DM.';

  @override
  String get directChatNoUsersFound => 'No users found.';

  @override
  String get newRoomNameRequired => 'Room name is required';

  @override
  String get newRoomCreateFailed => 'Could not create room';

  @override
  String get newDirectChatCreateFailed => 'Could not start chat';

  @override
  String get discoverJoinFailed => 'Could not join room';

  @override
  String get newRoomTitle => 'New Room';

  @override
  String get newRoomName => 'Room Name';

  @override
  String get newRoomAddress => 'Room Address';

  @override
  String get newRoomAddressHint => 'local-part or #local-part:server';

  @override
  String get newRoomDescription => 'Room Description';

  @override
  String get newRoomPublish => 'Publish in room directory';

  @override
  String get newRoomPublishSubtitle =>
      'Lets people find the room in the directory';

  @override
  String get newRoomEncrypt => 'Encrypt messages';

  @override
  String get newRoomEncryptSubtitle =>
      'Encryption cannot usually be disabled after room creation.';

  @override
  String get newRoomCreating => 'Creating…';

  @override
  String get newRoomCreate => 'Create Room';

  @override
  String get newRoomInviteUsers => 'Invite users';

  @override
  String get newRoomSearchInvitee => 'Search user to invite';

  @override
  String get loginSubtitle => 'Sign in to your Matrix account';

  @override
  String get loginOr => 'or';

  @override
  String get loginServerLabel => 'Server Name or URL';

  @override
  String get loginServerRequired => 'Please enter a server name or URL';

  @override
  String get loginContinue => 'Continue';

  @override
  String get loginSignIn => 'Sign In';

  @override
  String get loginServer => 'Server';

  @override
  String get loginNoMethodsTitle => 'No supported login methods found';

  @override
  String get loginNoMethodsMessage =>
      'This server does not support password or single sign-on login.';

  @override
  String get loginPasswordSection => 'Password';

  @override
  String get loginUsername => 'Username';

  @override
  String get loginUsernameRequired => 'Please enter your username';

  @override
  String get loginPassword => 'Password';

  @override
  String get loginPasswordRequired => 'Please enter your password';

  @override
  String get loginShowPassword => 'Show password';

  @override
  String get loginHidePassword => 'Hide password';

  @override
  String get loginFailed => 'Login failed';

  @override
  String get loginServerUnreachable => 'Could not connect to this server';

  @override
  String get loginInsecureTitle => 'Connection without encryption';

  @override
  String loginInsecurePlaintext(String homeserver) {
    return '$homeserver doesn\'t use HTTPS. Your password and everything else this app sends to the server travel unencrypted, and others on the network could read or change them.\n\nOnly continue if you trust this network and the server.';
  }

  @override
  String loginInsecureDowngraded(String server, String homeserver) {
    return '$server was looked up over HTTPS, but it names $homeserver as its homeserver, which doesn\'t use HTTPS. Your password and everything else this app sends to the server would travel unencrypted, and others on the network could read or change them.\n\nOnly continue if you trust this network and the server.';
  }

  @override
  String get loginInsecureContinue => 'Continue without encryption';

  @override
  String get loginIncorrectCredentials => 'Incorrect username or password';

  @override
  String get loginBrowserSuccessTitle => 'Signed in';

  @override
  String get loginBrowserSuccessMessage =>
      'You can close this tab and return to Meteor.';

  @override
  String get loginBrowserFailureTitle => 'Sign-in failed';

  @override
  String get loginBrowserFailureMessage =>
      'You can close this tab and try again in Meteor.';

  @override
  String get loginServerRefused =>
      'The server refused this sign-in. Contact its administrator if this keeps happening.';

  @override
  String get loginSlidingSyncUnsupported =>
      'This server doesn\'t support sliding sync, which Meteor requires. Ask the server admin to enable it, or use another server.';

  @override
  String get loginBrowserLaunchFailed =>
      'Could not open browser for OAuth login';

  @override
  String get loginSsoSection => 'Single Sign-On';

  @override
  String get loginListSeparator => ', ';

  @override
  String get loginWaitingForBrowser => 'Waiting for browser…';

  @override
  String get loginNotificationChannel => 'Sign-in';

  @override
  String get loginFinishing => 'Finishing sign-in…';

  @override
  String get loginContinueWithSso => 'Continue with Single Sign-On';

  @override
  String get loginCreateAccount => 'Create account';

  @override
  String loginContinueWithProvider(String provider) {
    return 'Continue with $provider';
  }

  @override
  String get loginCompleteInBrowser =>
      'Complete the login in your browser, then return to Meteor.';

  @override
  String get notificationNewMessage => 'New message';

  @override
  String notificationMentionBody(String body) {
    return '@ $body';
  }

  @override
  String notificationSenderBody(String sender, String message) {
    return '$sender: $message';
  }

  @override
  String get notificationGenericBody => 'You have a new message';

  @override
  String get notificationChannelName => 'Messages';

  @override
  String get notificationChannelDescription => 'New chat messages';

  @override
  String get notificationReplyAction => 'Reply';

  @override
  String get notificationReplyHint => 'Write a reply';

  @override
  String get notificationMarkReadAction => 'Mark as read';

  @override
  String get notificationYou => 'You';

  @override
  String notificationReplyNotSent(String text) {
    return 'Not sent yet, open the chat to check: $text';
  }

  @override
  String get notificationOpenAction => 'Open';

  @override
  String appBadgeDescription(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count unread messages',
      one: '1 unread message',
    );
    return '$_temp0';
  }

  @override
  String messageReadBy(int count) {
    return 'Read by $count';
  }

  @override
  String get messageAddedToStickers => 'Added to your stickers';

  @override
  String get messageAddToStickersFailed => 'Could not add to your stickers';

  @override
  String get messageCopied => 'Message copied';

  @override
  String get messageActionCopyLink => 'Copy link';

  @override
  String get permalinkCopied => 'Link copied';

  @override
  String get permalinkCopyFailed => 'Could not copy the link';

  @override
  String get messageActionReply => 'Reply';

  @override
  String get messageActionReplyInThread => 'Reply in thread';

  @override
  String get messageActionReplyPrivately => 'Reply privately';

  @override
  String messagePrivateReplyQuoteHeader(String sender, String room) {
    return '$sender wrote in $room:';
  }

  @override
  String get messageActionSaveImage => 'Save';

  @override
  String get messageActionCopyImage => 'Copy image';

  @override
  String get messageImageCopyFailed => 'Could not copy the image';

  @override
  String get messageActionCopy => 'Copy';

  @override
  String get messageActionSelectText => 'Select text';

  @override
  String get messageActionForward => 'Forward';

  @override
  String get messageActionSelect => 'Select';

  @override
  String get messageActionPin => 'Pin';

  @override
  String get messageActionUnpin => 'Unpin';

  @override
  String get messageActionAddToStickers => 'Add to my stickers';

  @override
  String get messageActionTranscribe => 'Transcribe audio';

  @override
  String get messageActionMore => 'More';

  @override
  String get messageActionReport => 'Report';

  @override
  String get messageActionDelete => 'Delete';

  @override
  String get messageReportTitle => 'Report message?';

  @override
  String get messageReportExplanation =>
      'This sends the message and your reason to your homeserver administrators.';

  @override
  String get messageReportReasonLabel => 'Reason (optional)';

  @override
  String get messageReportReasonHint =>
      'Describe why this message is inappropriate';

  @override
  String get messageReportConfirm => 'Report';

  @override
  String get messageReported => 'Message reported';

  @override
  String get messageReportFailed => 'Could not report message';

  @override
  String roomReportTitle(String roomName) {
    return 'Report $roomName?';
  }

  @override
  String get roomReportExplanation =>
      'This sends the room and your reason to your homeserver administrators.';

  @override
  String get roomReportReasonHint => 'Describe why this room is inappropriate';

  @override
  String get roomReportAlsoLeave => 'Also leave the room';

  @override
  String get roomReport => 'Report room';

  @override
  String get roomReported => 'Room reported';

  @override
  String get roomReportFailed => 'Could not report the room';

  @override
  String get messageResendFailed => 'Could not resend message';

  @override
  String get messageDiscardFailed => 'Could not discard message';

  @override
  String get messageDeleteFailed => 'Could not delete message';

  @override
  String get messagePinFailed => 'Could not pin message';

  @override
  String get messageUnpinFailed => 'Could not unpin message';

  @override
  String get messageCopyEntire => 'Copy entire message';

  @override
  String get messageSelectTextHint =>
      'Long press a word, then drag the handles.';

  @override
  String get messagePollEnd => 'End poll';

  @override
  String messagePollVotes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count votes',
      one: '1 vote',
    );
    return '$_temp0';
  }

  @override
  String messagePollEnded(String votes) {
    return 'Poll ended · $votes';
  }

  @override
  String get messagePollResultsHidden => 'Results hidden until poll ends';

  @override
  String get messageMoreEmojis => 'More emojis';

  @override
  String get messageReactWithEmoji => 'React with emoji';

  @override
  String get messageCustomEmojiTab => 'Custom';

  @override
  String get messageSending => 'Sending';

  @override
  String get messageNotDeliveredShowOptions => 'Not delivered. Show options.';

  @override
  String get messageWaitingToSendShowOptions =>
      'Waiting to send. Show options.';

  @override
  String get messageNotDeliveredTapToRetry => 'Not delivered · Tap to retry';

  @override
  String messageHeldBackIdentityChanged(String name) {
    return 'Not sent: $name\'s identity has changed';
  }

  @override
  String messageHeldBackIdentitiesChanged(int count) {
    return 'Not sent: $count members\' identities have changed';
  }

  @override
  String get messageHeldBackIdentityChangedHint =>
      'You had verified them, and their new identity gets no keys from you. Once you verify them again or withdraw your verification on their profile, you can send it again.';

  @override
  String get unsentChangeDiscard => 'Discard change';

  @override
  String messageHeldBackReview(String name) {
    return 'Review $name';
  }

  @override
  String messageDeleteTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Delete $count messages?',
      one: 'Delete message?',
    );
    return '$_temp0';
  }

  @override
  String messageDeleteExplanation(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'These messages will be removed for everyone in this room. This cannot be undone.',
      one: 'The message will be removed for everyone in this room. This cannot be undone.',
    );
    return '$_temp0';
  }

  @override
  String messageReadIndicator(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count read. Show readers.',
      one: 'Read. Show readers.',
    );
    return '$_temp0';
  }

  @override
  String messageReadAt(String time) {
    return 'Read at $time';
  }

  @override
  String get messageReadNoTime => 'Read';

  @override
  String messageReadDirectIndicator(String status) {
    return '$status. Show reader.';
  }

  @override
  String get messagePinned => 'Pinned';

  @override
  String get messageEdited => 'Edited';

  @override
  String get messageEditedShowHistory => 'Edited. Show edit history';

  @override
  String get messageEditHistory => 'Edit history';

  @override
  String get messageEditHistoryLoadFailed => 'Could not load the edit history';

  @override
  String get messageVersionOriginal => 'Original';

  @override
  String get messageVersionNoText => 'No text';

  @override
  String get messageVersionCurrent => 'Current';

  @override
  String get messageOriginal => 'Original message';

  @override
  String get messageNotLoaded => 'Message not loaded';

  @override
  String get messageReplyLoading => 'Loading message…';

  @override
  String get messageReplyUnavailable => 'Message unavailable';

  @override
  String get messageJumpToReplied => 'Jump to replied message';

  @override
  String get transcriptionUnavailable => 'Transcription unavailable';

  @override
  String get transcriptionTitle => 'Transcript';

  @override
  String get audioUnableToLoad => 'Unable to load';

  @override
  String get audioLoading => 'Loading audio…';

  @override
  String messageOpenProfileOf(String name) {
    return 'Open $name profile';
  }

  @override
  String get messageAvatarProfile => 'Profile';

  @override
  String get messageAvatarMention => 'Mention';

  @override
  String get messageFileSendFailed => 'Could not send file';

  @override
  String get messageFileEmpty => 'Empty files cannot be sent';

  @override
  String messageFileReplyingTo(String name) {
    return 'Replying to $name';
  }

  @override
  String get messageFileSend => 'Send';

  @override
  String get messageFileSaveFailed => 'Could not save file';

  @override
  String get messageFileChooseLocationFailed =>
      'Could not choose a save location';

  @override
  String get messageFileChoosingLocation => 'Choosing save location…';

  @override
  String messageFileDownload(String fileName) {
    return 'Download $fileName';
  }

  @override
  String messageFileTypeByExtension(String extension) {
    return '$extension file';
  }

  @override
  String get messageFileTypeText => 'Text file';

  @override
  String get messageFileTypeAudio => 'Audio file';

  @override
  String get messageFileTypeVideo => 'Video file';

  @override
  String get messageFileTypeImage => 'Image file';

  @override
  String get messageFileTypeGeneric => 'File';

  @override
  String get imageEditorDiscardTitle => 'Discard edits?';

  @override
  String get imageEditorDiscardMessage =>
      'Your changes will be lost if you leave.';

  @override
  String get imageEditorStay => 'Stay';

  @override
  String get imageEditorExit => 'Exit';

  @override
  String get imageEditorExportFailed => 'Could not export image';

  @override
  String get imageEditorRestoreFailed => 'Could not restore edit history';

  @override
  String get imageEditorEditFailed => 'Could not edit image';

  @override
  String get imageEditorCropFailed => 'Could not crop image';

  @override
  String get imageEditorBack => 'Back';

  @override
  String get imageEditorMoveCanvas => 'Move canvas';

  @override
  String get imageEditorDoodle => 'Doodle';

  @override
  String get imageEditorCrop => 'Crop';

  @override
  String get imageEditorApplyCrop => 'Apply crop';

  @override
  String get imageEditorUndo => 'Undo';

  @override
  String get imageEditorRedo => 'Redo';

  @override
  String get imageEditorRotateRight => 'Rotate right';

  @override
  String get imageEditorFlipHorizontal => 'Flip horizontal';

  @override
  String get imageEditorFlipVertical => 'Flip vertical';

  @override
  String get imageEditorZoomOut => 'Zoom out';

  @override
  String get imageEditorFitToViewport => 'Fit to viewport';

  @override
  String get imageEditorZoomIn => 'Zoom in';

  @override
  String get imageEditorDoodleColor => 'Doodle color';

  @override
  String get imageEditorMosaic => 'Mosaic';

  @override
  String get imageEditorMosaicBrushSize => 'Brush size';

  @override
  String get imagePackUnsupportedFormat => 'This image format is not supported';

  @override
  String get imagePackLoadFailed => 'Couldn\'t load stickers and emoji';

  @override
  String get imagePackUpdateFailed => 'Couldn\'t update your pack';

  @override
  String imagePackRemoveTitle(String shortcode) {
    return 'Remove :$shortcode:?';
  }

  @override
  String get imagePackRemoveMessage =>
      'It will no longer appear in your stickers and emoji. Messages that already use it are not affected.';

  @override
  String get imagePackStickers => 'Stickers';

  @override
  String get imagePackEmoji => 'Emoji';

  @override
  String get imagePackSticker => 'Sticker';

  @override
  String get imagePackDismiss => 'Dismiss';

  @override
  String get imagePackSourceUser => 'Your personal pack · long-press to remove';

  @override
  String get imagePackSourceRoom => 'Room pack';

  @override
  String get imagePackSourceGlobal => 'Room pack enabled in all rooms';

  @override
  String get imagePackAllRooms => 'All rooms';

  @override
  String get imagePackAddToMyPack => 'Add to my pack';

  @override
  String imagePackEmptyTitle(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'stickers': 'No stickers yet',
      'other': 'No custom emoji yet',
    });
    return '$_temp0';
  }

  @override
  String get imagePackEmptyEditable =>
      'Add images from your device, or long-press a sticker someone sent and choose \"Add to my stickers\". Room packs show up here too.';

  @override
  String imagePackEmptyReadOnly(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'stickers': 'This pack has no stickers.',
      'other': 'This pack has no custom emoji.',
    });
    return '$_temp0';
  }

  @override
  String get imagePackAddSticker => 'Add sticker';

  @override
  String get imagePackAddEmoji => 'Add emoji';

  @override
  String get imagePackShortcode => 'Shortcode';

  @override
  String get imagePackShortcodeHelper =>
      'Type it between colons to use it as emoji';

  @override
  String get imagePackAdd => 'Add';

  @override
  String get imagePackSearchCustomEmoji => 'Search custom emoji';

  @override
  String get imagePackSearchHint => ':shortcode:';

  @override
  String get imagePackNoCustomEmoji =>
      'No custom emoji yet. Image packs of this room, your own pack, and packs you enabled everywhere show up here.';

  @override
  String imagePackNoCustomEmojiMatch(String query) {
    return 'No custom emoji match \"$query\".';
  }

  @override
  String get transcriptionPreparing => 'Preparing audio…';

  @override
  String get transcriptionInProgress => 'Transcribing with Apple Speech…';

  @override
  String get transcriptionNoSpeech => 'No speech was detected.';

  @override
  String get transcriptionFailed => 'Could not transcribe this audio.';

  @override
  String get transcriptionAudioUnavailable => 'Audio could not be loaded.';

  @override
  String get transcriptionAudioTimeout => 'Audio took too long to load.';

  @override
  String get transcriptionPermissionDenied =>
      'Speech recognition permission was denied.';

  @override
  String get transcriptionSpeechUnavailable =>
      'Speech recognition is not available right now.';

  @override
  String get transcriptionOnDeviceUnsupported =>
      'This device doesn\'t support on-device transcription for this language.';

  @override
  String get transcriptionDictationDisabled =>
      'Transcribing on this device needs Dictation, which is off in system settings. You can turn it on there.';

  @override
  String get transcriptionLanguageUnsupported =>
      'Speech recognition doesn\'t support this language.';

  @override
  String get galleryImageStillLoading => 'Image is still loading';

  @override
  String get galleryBack => 'Back';

  @override
  String get galleryShare => 'Share';

  @override
  String get galleryImageTooLarge =>
      'This image is too large to show here. Save it to open it in another app.';

  @override
  String get spoilerTapToReveal => 'Spoiler, tap to reveal';

  @override
  String spoilerWithReasonTapToReveal(String reason) {
    return 'Spoiler: $reason, tap to reveal';
  }

  @override
  String get spoilerImageTapToReveal => 'Spoiler image, tap to reveal';

  @override
  String spoilerImageWithReasonTapToReveal(String reason) {
    return 'Spoiler image: $reason, tap to reveal';
  }

  @override
  String get spoilerLabel => 'Spoiler';

  @override
  String spoilerLabelWithReason(String reason) {
    return 'Spoiler: $reason';
  }

  @override
  String messageTableSemantics(int rows, int columns) {
    String _temp0 = intl.Intl.pluralLogic(
      rows,
      locale: localeName,
      other: '$rows rows',
      one: '1 row',
    );
    String _temp1 = intl.Intl.pluralLogic(
      columns,
      locale: localeName,
      other: '$columns columns',
      one: '1 column',
    );
    return 'Table with $_temp0 and $_temp1';
  }

  @override
  String get messageDetailsFallbackSummary => 'Details';

  @override
  String get messageCustomEmoji => 'Custom emoji';

  @override
  String get messagePreviewSticker => 'Sticker';

  @override
  String get messagePreviewImage => 'Image';

  @override
  String get messagePreviewVideo => 'Video';

  @override
  String messagePreviewStickerWithDescription(String description) {
    return '$description Sticker';
  }

  @override
  String get messagePreviewVoiceMessage => 'Voice message';

  @override
  String get messagePreviewAudio => 'Audio';

  @override
  String messagePreviewFile(String fileName) {
    return 'File: $fileName';
  }

  @override
  String get messagePreviewAttachment => 'Attachment';

  @override
  String messagePreviewPoll(String question) {
    return 'Poll: $question';
  }

  @override
  String messagePreviewReaction(String reaction, String message) {
    return 'Reacted with $reaction to your message \"$message\"';
  }

  @override
  String messagePreviewReactionBy(
    String sender,
    String reaction,
    String message,
  ) {
    return '$sender reacted with $reaction to your message \"$message\"';
  }

  @override
  String messageEmote(String sender, String message) {
    return '* $sender $message';
  }

  @override
  String get messagePreviewGeneric => 'Message';

  @override
  String get messagePreviewUnableToDecrypt => 'Unable to decrypt message';

  @override
  String get messagePreviewEncrypted => 'Encrypted message';

  @override
  String get messagePreviewDeleted => 'Message deleted';

  @override
  String get messageDeletedByYou => 'You deleted a message';

  @override
  String messageDeletedOthersByYou(String sender) {
    return 'You deleted $sender\'s message';
  }

  @override
  String messageDeletedOwnBy(String name) {
    return '$name deleted a message';
  }

  @override
  String messageDeletedOthersBy(String name, String sender) {
    return '$name deleted $sender\'s message';
  }

  @override
  String messageDeletedWithReason(String deletion, String reason) {
    return '$deletion. Reason: $reason';
  }

  @override
  String get callStartVoice => 'Start voice call';

  @override
  String get callJoin => 'Join call';

  @override
  String get callReturn => 'Return to call';

  @override
  String get callOpenSlotTitle => 'Calls are off in this room';

  @override
  String get callOpenSlotBody =>
      'Turn calls on so that every member can start and join them.';

  @override
  String get callOpenSlotAction => 'Turn on calls';

  @override
  String get callOpenSlotFailed => 'Could not turn on calls';

  @override
  String get callUnavailableTitle => 'Calls unavailable';

  @override
  String get callNotOpened =>
      'An admin has not turned on calls in this room yet.';

  @override
  String get callKeptOut =>
      'Your role in this room does not allow joining calls.';

  @override
  String get callUnknownEncryption =>
      'Calls in this room use an encryption Meteor does not support.';

  @override
  String get callNoSfu => 'Your homeserver does not offer calls.';

  @override
  String get callIncomingVoice => 'Incoming voice call';

  @override
  String callIncomingInRoom(String room) {
    return 'Call in $room';
  }

  @override
  String get callAnswer => 'Answer';

  @override
  String get callDecline => 'Decline';

  @override
  String get callChannelRinging => 'Incoming calls';

  @override
  String get callChannelOngoing => 'Ongoing calls';

  @override
  String get callCalling => 'Calling…';

  @override
  String get callWaiting => 'Waiting for others…';

  @override
  String get callConnecting => 'Connecting…';

  @override
  String get callReconnecting => 'Reconnecting…';

  @override
  String get callEnded => 'Call ended';

  @override
  String callEndOthersLeft(String name) {
    return '$name hung up';
  }

  @override
  String get callEndRemovedElsewhere => 'The call was ended on another device';

  @override
  String get callEndSlotClosed => 'Calls were turned off in this room';

  @override
  String callEndDeclined(String name) {
    return '$name declined';
  }

  @override
  String get callEndUnanswered => 'No answer';

  @override
  String callSfu(String host) {
    return 'Connected via $host';
  }

  @override
  String get callSfuExplanation =>
      'This server relays the call\'s audio and can see your IP address.';

  @override
  String get callMediaNotEncrypted => 'Media is not encrypted';

  @override
  String get callMediaNotEncryptedDetails =>
      'This room is not encrypted, so the call\'s audio passes the server unencrypted.';

  @override
  String get callPeerUnverified => 'The other device is not verified';

  @override
  String get callPeerUnverifiedDetails =>
      'Its owner has not set up cross-signing, so nobody can vouch for it.';

  @override
  String callPeerUndecryptable(String name) {
    return 'Cannot decrypt $name\'s audio';
  }

  @override
  String get callPeerMuted => 'Muted';

  @override
  String get callMute => 'Mute';

  @override
  String get callUnmute => 'Unmute';

  @override
  String get callHangUp => 'Hang up';

  @override
  String get callAudioDevices => 'Audio devices';

  @override
  String get callAudioOutput => 'Speaker';

  @override
  String get callAudioInput => 'Microphone';

  @override
  String get callSystemDevice => 'System default';

  @override
  String get callNoSpeaker => 'No speaker found';

  @override
  String get callNoMicrophone => 'No microphone found';

  @override
  String get callMinimize => 'Minimize call';

  @override
  String get callRouteEarpiece => 'Earpiece';

  @override
  String get callRouteSpeaker => 'Speaker';

  @override
  String get callRouteRefused => 'The call could not be played there.';

  @override
  String get callRouteWiredHeadset => 'Wired headset';

  @override
  String get callClose => 'Close';

  @override
  String get callOpenChat => 'Open chat';

  @override
  String get callLearnMore => 'Learn more';

  @override
  String get callIncomingTitle => 'Incoming call';

  @override
  String callMiniInCall(String duration) {
    return 'In call · $duration';
  }

  @override
  String callIncomingShortcuts(String answer, String decline) {
    return '$answer to answer · $decline to decline';
  }

  @override
  String get callRetry => 'Try again';

  @override
  String get callMicrophoneDenied =>
      'Meteor may not use the microphone, so nobody hears you.';

  @override
  String get callAllowMicrophone => 'Allow microphone';

  @override
  String get callMicrophoneFailed => 'The microphone could not be used.';

  @override
  String get callJoinFailed => 'Could not join the call';

  @override
  String get callNoAudioService =>
      'No sound service is running, which calls need.';

  @override
  String get callSessionFailed => 'Could not get into the call';

  @override
  String get callSfuUnreachable => 'Could not reach the call server';

  @override
  String get callReplaced => 'The call was taken over on another device';

  @override
  String get callMediaFailed => 'Could not start the call\'s audio';

  @override
  String callWith(String name) {
    return 'Call with $name';
  }

  @override
  String get callStartVideo => 'Start video call';

  @override
  String get callJoinVideo => 'Join with video';

  @override
  String get callSelf => 'You';

  @override
  String get callUnknownParticipant => 'Unknown participant';

  @override
  String get callUnknownParticipantDetails => 'Not a member of this call';

  @override
  String callUnknownParticipants(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count unknown participants are in the call',
      one: '1 unknown participant is in the call',
    );
    return '$_temp0';
  }

  @override
  String get callUnknownParticipantsDetails =>
      'The call server has media from them, but no member of this room claims it, so who sends it is unknown.';

  @override
  String get callTileNoMedia => 'Connecting media…';

  @override
  String get callTileSpeaking => 'Speaking';

  @override
  String get callTileUndecryptable => 'Cannot decrypt media';

  @override
  String get callTilePin => 'Show large';

  @override
  String get callTileUnpin => 'Show everyone';

  @override
  String get callEndEveryoneLeft => 'Everyone else left';

  @override
  String get callCameraFailed => 'The camera could not be used.';

  @override
  String get callCameraOn => 'Turn on camera';

  @override
  String get callCameraOff => 'Turn off camera';

  @override
  String get callSwitchCamera => 'Switch camera';

  @override
  String get callDevices => 'Devices';

  @override
  String get callCamera => 'Camera';

  @override
  String callInRoom(String room) {
    return 'Call in $room';
  }

  @override
  String get shortcutsToggleCamera => 'Turn the camera on or off in a call';

  @override
  String get shortcutsCallsSection => 'Calls';

  @override
  String get shortcutsAnswerCall => 'Answer the ringing call';

  @override
  String get shortcutsDeclineCall => 'Decline the ringing call';

  @override
  String get shortcutsToggleMute => 'Mute or unmute in a call';

  @override
  String get messagePreviewIncomingCall => 'Incoming call';

  @override
  String messagePreviewCall(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Video call',
      'other': 'Voice call',
    });
    return '$_temp0';
  }

  @override
  String callTileOngoing(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Video call in progress',
      'other': 'Voice call in progress',
    });
    return '$_temp0';
  }

  @override
  String callTileMissed(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Missed video call',
      'other': 'Missed voice call',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclined(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Declined video call',
      'other': 'Declined voice call',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclinedByOthers(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Video call declined',
      'other': 'Voice call declined',
    });
    return '$_temp0';
  }

  @override
  String callTileNoAnswer(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Video call, no answer',
      'other': 'Voice call, no answer',
    });
    return '$_temp0';
  }

  @override
  String callTileStartedBy(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'Started by you',
      'other': 'Started by $name',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclinedBy(String names) {
    return 'Declined by $names';
  }

  @override
  String callTileParticipants(String names) {
    return 'With $names';
  }

  @override
  String get callTileYou => 'You';

  @override
  String get callTileNameSeparator => ', ';

  @override
  String get callTileFactSeparator => ' · ';

  @override
  String get callTileJoin => 'Join';

  @override
  String get callTileHangUp => 'Hang up';

  @override
  String get messagePreviewSending => 'Sending…';

  @override
  String roomEventMemberJoined(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You joined the room',
      'other': '$name joined the room',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberLeft(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You left the room',
      'other': '$name left the room',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberInvited(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You invited $target',
      'target': '$sender invited you',
      'other': '$sender invited $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationAccepted(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You accepted the invitation',
      'other': '$name accepted the invitation',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationRejected(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You declined the invitation',
      'other': '$name declined the invitation',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationRevoked(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You revoked the invitation for $target',
      'target': '$sender revoked your invitation',
      'other': '$sender revoked the invitation for $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberKicked(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You removed $target from the room',
      'target': '$sender removed you from the room',
      'other': '$sender removed $target from the room',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberBanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You banned $target',
      'target': '$sender banned you',
      'other': '$sender banned $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberUnbanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You unbanned $target',
      'target': '$sender unbanned you',
      'other': '$sender unbanned $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberKickedAndBanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You removed and banned $target',
      'target': '$sender removed and banned you',
      'other': '$sender removed and banned $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockRequested(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You requested to join the room',
      'other': '$name requested to join the room',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockAccepted(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You accepted the join request from $target',
      'target': '$sender accepted your join request',
      'other': '$sender accepted the join request from $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockRetracted(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You withdrew the join request',
      'other': '$name withdrew the join request',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockDenied(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': 'You denied the join request from $target',
      'target': '$sender denied your join request',
      'other': '$sender denied the join request from $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventDisplayNameChanged(
    String perspective,
    String name,
    String newName,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed your display name to $newName',
      'other': '$name changed their display name to $newName',
    });
    return '$_temp0';
  }

  @override
  String roomEventDisplayNameRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You removed your display name',
      'other': '$name removed their display name',
    });
    return '$_temp0';
  }

  @override
  String roomEventAvatarChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed your avatar',
      'other': '$name changed their avatar',
    });
    return '$_temp0';
  }

  @override
  String roomEventAvatarRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You removed your avatar',
      'other': '$name removed their avatar',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomCreated(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You created the room',
      'other': '$name created the room',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomNameChanged(
    String perspective,
    String name,
    String roomName,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed the room name to $roomName',
      'other': '$name changed the room name to $roomName',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomNameRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You removed the room name',
      'other': '$name removed the room name',
    });
    return '$_temp0';
  }

  @override
  String roomEventTopicChanged(String perspective, String name, String topic) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed the topic to $topic',
      'other': '$name changed the topic to $topic',
    });
    return '$_temp0';
  }

  @override
  String roomEventTopicRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You removed the topic',
      'other': '$name removed the topic',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomAvatarChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed the room avatar',
      'other': '$name changed the room avatar',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomAvatarRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You removed the room avatar',
      'other': '$name removed the room avatar',
    });
    return '$_temp0';
  }

  @override
  String roomEventEncryptionEnabled(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You enabled end-to-end encryption',
      'other': '$name enabled end-to-end encryption',
    });
    return '$_temp0';
  }

  @override
  String roomEventMessagePinned(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You pinned a message',
      'other': '$name pinned a message',
    });
    return '$_temp0';
  }

  @override
  String roomEventMessageUnpinned(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You unpinned a message',
      'other': '$name unpinned a message',
    });
    return '$_temp0';
  }

  @override
  String roomEventPinnedMessagesChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You changed the pinned messages',
      'other': '$name changed the pinned messages',
    });
    return '$_temp0';
  }

  @override
  String roomEventGeneric(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': 'You updated the room',
      'other': '$name updated the room',
    });
    return '$_temp0';
  }

  @override
  String get spacesAddTooltip => 'Add Space';

  @override
  String get spacesCreate => 'Create a space';

  @override
  String get spacesCreateSubtitle => 'Group rooms and people together';

  @override
  String get spacesJoin => 'Join a space';

  @override
  String get spacesJoinSubtitle => 'Browse public spaces or enter an address';

  @override
  String get newSpaceTitle => 'New Space';

  @override
  String get newSpaceName => 'Space name';

  @override
  String get newSpaceTopic => 'Topic (optional)';

  @override
  String get newSpaceVisibility => 'Who can join';

  @override
  String get newSpacePrivate => 'Private';

  @override
  String get newSpacePublic => 'Public';

  @override
  String get newSpacePrivateDescription =>
      'Only people you invite can join this space.';

  @override
  String get newSpacePublicDescription =>
      'Anyone can find this space in the directory and join it.';

  @override
  String get newSpaceAddress => 'Space address';

  @override
  String get newSpaceAddressHint => 'my-space';

  @override
  String get newSpaceCreate => 'Create Space';

  @override
  String get newSpaceNameRequired => 'Space name is required';

  @override
  String get newSpaceCreateFailed => 'Could not create space';

  @override
  String get newSpaceChooseAvatar => 'Choose space avatar';

  @override
  String get spaceAddRoomsTooltip => 'Add Rooms';

  @override
  String spaceAddToSpaceTitle(String spaceName) {
    return 'Add to $spaceName';
  }

  @override
  String get spaceAddExistingRooms => 'Add existing rooms';

  @override
  String get spaceAddExistingRoomsSubtitle =>
      'Rooms and spaces you have joined';

  @override
  String get spaceCreateRoomInSpace => 'Create a new room';

  @override
  String get spaceCreateRoomInSpaceSubtitle =>
      'The new room is added to this space';

  @override
  String spaceAddRoomsAction(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Add $count',
      zero: 'Add',
    );
    return '$_temp0';
  }

  @override
  String get spaceAddRoomsEmpty =>
      'No other rooms to add. Join or create a room first.';

  @override
  String get spaceAddRoomsFailed => 'Could not add the rooms to the space';

  @override
  String get discoverSpacesTitle => 'Join a Space';

  @override
  String get discoverSpacesHint => 'Search spaces, or enter #address or !id';

  @override
  String get discoverRoomsHint => 'Search, or enter #address or !id';

  @override
  String discoverSpaceSubtitle(String address) {
    return 'Space · $address';
  }

  @override
  String get discoverJoinSpaceFailed => 'Could not join space';

  @override
  String get discoverOpen => 'Open';

  @override
  String get discoverEmptyDirectory => 'No public rooms in this directory';

  @override
  String get discoverEmptySpaceDirectory =>
      'No public spaces in this directory';

  @override
  String get discoverEmptyHint =>
      'Search by name, enter an address such as #room:example.org, or browse another server\'s directory.';

  @override
  String get discoverBrowseOtherServer => 'Browse another server';

  @override
  String discoverNoMatches(String query) {
    return 'No rooms match “$query”';
  }

  @override
  String discoverNoSpaceMatches(String query) {
    return 'No spaces match “$query”';
  }

  @override
  String get discoverClearServer => 'Back to the current server';

  @override
  String get roomLinkMessageHint =>
      'The link points to a message in this room.';

  @override
  String get roomLinkAcceptInvite => 'Accept invite';

  @override
  String newRoomInSpaceTitle(String spaceName) {
    return 'New Room in $spaceName';
  }

  @override
  String newRoomNotAddedToSpace(String spaceName) {
    return 'The room was created, but it could not be added to $spaceName';
  }

  @override
  String get settingsKeyboardShortcuts => 'Keyboard shortcuts';

  @override
  String get shortcutsTitle => 'Keyboard shortcuts';

  @override
  String get shortcutsDone => 'Done';

  @override
  String get shortcutsNavigationSection => 'Navigation';

  @override
  String get shortcutsOpenRoomSwitcher => 'Jump to a room';

  @override
  String get shortcutsSearchRoom => 'Search messages in this room';

  @override
  String get shortcutsJumpToDate => 'Jump to a date in this room';

  @override
  String get shortcutsFocusComposer => 'Return to the message field';

  @override
  String get shortcutsShowHelp => 'Show keyboard shortcuts';

  @override
  String get shortcutsRoomSwitcherSection => 'Room switcher';

  @override
  String get shortcutsMoveSelection => 'Move the selection';

  @override
  String get shortcutsOpenSelection => 'Open the selected room';

  @override
  String get shortcutsClose => 'Close';

  @override
  String get shortcutsComposerSection => 'Message field';

  @override
  String get shortcutsSend => 'Send';

  @override
  String get shortcutsNewLine => 'New line';

  @override
  String get shortcutsCancelReplyOrEdit => 'Cancel reply or edit';

  @override
  String get shortcutsFormattingSection => 'Formatting';

  @override
  String get shortcutsFormattingNote =>
      'Applies to the selected text. With no text selected, the link shortcut opens the room switcher.';

  @override
  String get shortcutsImageViewerSection => 'Image viewer';

  @override
  String get shortcutsPreviousNextImage => 'Previous or next image';

  @override
  String get shortcutsSelectionSection => 'Selecting messages';

  @override
  String get shortcutsClick => 'click';

  @override
  String get shortcutsSelectUpToClicked =>
      'Select everything up to the clicked message';

  @override
  String get shortcutsExtendSelection =>
      'Extend or shrink the selection by a message';

  @override
  String get shortcutsPreviousNextRoom => 'Previous or next room';

  @override
  String get shortcutsPreviousNextUnreadRoom =>
      'Previous or next room with unread messages';

  @override
  String get shortcutsEditLastMessage =>
      'Edit your last message, in an empty message field';

  @override
  String get shortcutsReplyToAdjacentMessage =>
      'Reply to the previous or next message';

  @override
  String get roomSwitcherHint => 'Jump to a room';

  @override
  String get roomSwitcherNoResults => 'No matching rooms';

  @override
  String get composeDraftTargetSender => 'a message';

  @override
  String get roomTileDraftPrefix => 'Draft: ';

  @override
  String get roomTileTypingDirect => 'typing';

  @override
  String roomTileTypingOne(String name) {
    return '$name is typing';
  }

  @override
  String roomTileTypingTwo(String first, String second) {
    return '$first and $second are typing';
  }

  @override
  String roomTileTypingMany(int count) {
    return '$count people are typing';
  }

  @override
  String chatHeaderMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String get composePendingEdit => 'An edit is not saved yet';

  @override
  String get composeContinueEdit => 'Continue editing';

  @override
  String get directorySearchFailed => 'Search failed';

  @override
  String get roomNotificationModeTitle => 'Notifications';

  @override
  String get roomNotificationModeAllMessages => 'All messages';

  @override
  String get roomNotificationModeMentionsOnly => 'Mentions only';

  @override
  String get roomNotificationModeMute => 'Mute';

  @override
  String get roomNotificationModeSaveFailed =>
      'Could not change notifications for this room';

  @override
  String get roomNotificationModeGloballyOff =>
      'Notifications are turned off in Settings, so no room notifies.';

  @override
  String get roomNotificationModeGloballyMentionsOnly =>
      'Mentions only on this device is on in Settings, so rooms set to all messages also notify only for mentions here.';

  @override
  String get roomTileMuted => 'Muted';

  @override
  String get roomTileMentionsOnly => 'Mentions only';

  @override
  String get roomTileMute => 'Mute';

  @override
  String get roomTileUnmute => 'Unmute';

  @override
  String get roomListFilterUnread => 'Unread';

  @override
  String get roomListFilterMentions => 'Mentions';

  @override
  String get roomListFilterDirect => 'Direct';

  @override
  String roomListFilterLabel(String label, int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$label $count',
      zero: '$label',
    );
    return '$_temp0';
  }

  @override
  String get roomListFilterNoUnread => 'No unread chats';

  @override
  String get roomListFilterNoMentions => 'No unread mentions';

  @override
  String get roomListFilterNoDirect => 'No direct chats';

  @override
  String get roomListFilterRooms => 'Rooms';

  @override
  String get roomListFilterPinned => 'Pinned';

  @override
  String get roomListFilterLowPriority => 'Low priority';

  @override
  String get roomListFilterInvites => 'Invites';

  @override
  String get roomListFilterNoRooms => 'No rooms';

  @override
  String get roomListFilterNoPinned => 'No pinned chats';

  @override
  String get roomListFilterNoLowPriority => 'No low priority chats';

  @override
  String get roomListFilterNoInvites => 'No invites';

  @override
  String get roomListFilterNoMatches => 'No chats match these filters';

  @override
  String get roomTileMarkLowPriority => 'Mark as low priority';

  @override
  String get roomTileRemoveLowPriority => 'Remove low priority';

  @override
  String get roomTileMarkingLowPriority => 'Marking as low priority…';

  @override
  String get roomTileRemovingLowPriority => 'Removing low priority…';

  @override
  String get roomListLowPriorityFailed => 'Failed to update low priority';

  @override
  String get roomListFilterEmptyHint => 'Clear the filter to see all chats.';

  @override
  String get roomListFolderEmpty => 'No chats in this folder';

  @override
  String get roomListFolderSaveFailed => 'Failed to update folders';

  @override
  String get roomListFolderDeleteFailed => 'Failed to delete folder';

  @override
  String get roomFoldersTitle => 'Folders';

  @override
  String roomFoldersMessage(String roomName) {
    return 'Choose the folders $roomName appears in.';
  }

  @override
  String get roomFoldersIntro =>
      'Folders group your chats into filters above the list. They are saved to your account, so other Matrix apps can show them too.';

  @override
  String get roomFolderNew => 'New folder';

  @override
  String get roomFolderEdit => 'Edit folder';

  @override
  String get roomFolderDelete => 'Delete folder';

  @override
  String get roomFolderOptions => 'Folder options';

  @override
  String get roomFolderAdd => 'Add';

  @override
  String get roomFolderNameLabel => 'Name';

  @override
  String get roomFolderNameHint => 'e.g. Work';

  @override
  String get roomFolderNameTooLong => 'This name is too long';

  @override
  String get roomFolderNameTaken => 'A folder with this name already exists';

  @override
  String get roomFolderChats => 'Chats';

  @override
  String roomFolderSelectedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count selected',
      one: '1 selected',
    );
    return '$_temp0';
  }

  @override
  String get roomFolderPickChatsHint => 'Pick at least one chat';

  @override
  String roomFolderDeleteTitle(String name) {
    return 'Delete “$name”?';
  }

  @override
  String get roomFolderDeleteMessage =>
      'The chats stay in your list. The folder is also removed from other Matrix apps that show it.';

  @override
  String get roomTileAddToFolder => 'Add to folder';

  @override
  String get roomTileChangeFolders => 'Change folders';

  @override
  String get roomTileMarkUnread => 'Mark as unread';

  @override
  String get roomTileRemoveUnreadMark => 'Remove unread mark';

  @override
  String get roomTileMarkedUnread => 'Marked as unread';

  @override
  String get roomListMarkUnreadFailed => 'Couldn\'t update the unread mark';

  @override
  String get emojiGroupSmileysAndEmotion => 'Smileys & emotion';

  @override
  String get emojiGroupPeopleAndBody => 'People & body';

  @override
  String get emojiGroupAnimalsAndNature => 'Animals & nature';

  @override
  String get emojiGroupFoodAndDrink => 'Food & drink';

  @override
  String get emojiGroupTravelAndPlaces => 'Travel & places';

  @override
  String get emojiGroupActivities => 'Activities';

  @override
  String get emojiGroupObjects => 'Objects';

  @override
  String get emojiGroupSymbols => 'Symbols';

  @override
  String get emojiSearchHint => 'Search emoji';

  @override
  String get emojiSearchNoResults => 'No emoji found';

  @override
  String get emojiSkinTones => 'Skin tones';

  @override
  String get customEmojiTab => 'My emoji';

  @override
  String get customEmojiTitle => 'My emoji';

  @override
  String get customEmojiEmptyHint =>
      'Add emoji that aren\'t in the picker, such as flags';

  @override
  String get customEmojiAdd => 'Add emoji';

  @override
  String get customEmojiAddToMine => 'Add to my emoji';

  @override
  String get customEmojiAlreadyMine => 'In my emoji';

  @override
  String get customEmojiRename => 'Rename';

  @override
  String get customEmojiMoveToFront => 'Move to front';

  @override
  String get customEmojiUndo => 'Undo';

  @override
  String get customEmojiInputHint => 'Type or paste emoji';

  @override
  String get customEmojiNotEmoji => 'Not an emoji';

  @override
  String get customEmojiAlreadyAdded => 'Added';

  @override
  String get customEmojiLabelHint => 'Name or keywords (optional)';

  @override
  String get customEmojiAddButton => 'Add';

  @override
  String get customEmojiEditHint => 'Drag to reorder';

  @override
  String customEmojiRemoved(String emoji) {
    return 'Removed $emoji';
  }

  @override
  String customEmojiFull(int max) {
    return 'My emoji can hold up to $max emoji';
  }

  @override
  String customEmojiTooMany(int remaining, int max) {
    return 'Only $remaining more can be added (up to $max)';
  }

  @override
  String get settingsEmojiSkinTone => 'Default skin tone';

  @override
  String get settingsEmojiSkinToneDescription =>
      'Long-press or right-click an emoji in the picker for other tones';

  @override
  String get settingsDoubleTapReaction => 'Double-tap to react';

  @override
  String get settingsDoubleTapReactionDescription =>
      'Double-tap a message to react to it, and again to take the reaction back';

  @override
  String get settingsDoubleTapReactionEmoji => 'Double-tap reaction';

  @override
  String get recentEmojiTab => 'Recently used';

  @override
  String get settingsSendMessageShortcut => 'Send messages';

  @override
  String settingsSendMessageShortcutOption(String send, String newLine) {
    return '$send to send, $newLine for a new line';
  }

  @override
  String get emojiSkinToneNone => 'Default (yellow)';

  @override
  String get emojiSkinToneLight => 'Light';

  @override
  String get emojiSkinToneMediumLight => 'Medium-light';

  @override
  String get emojiSkinToneMedium => 'Medium';

  @override
  String get emojiSkinToneMediumDark => 'Medium-dark';

  @override
  String get emojiSkinToneDark => 'Dark';

  @override
  String attachmentSendTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Send $count attachments',
      one: 'Send attachment',
    );
    return '$_temp0';
  }

  @override
  String get attachmentCaptionHint => 'Add a caption';

  @override
  String attachmentRemove(String name) {
    return 'Remove $name';
  }

  @override
  String get attachmentEditImage => 'Edit image';

  @override
  String get attachmentUnnamed => 'Files from another app';

  @override
  String get attachmentRemoveUnusable =>
      'Remove the attachments that cannot be sent to continue';

  @override
  String get attachmentDropHint => 'Drop files to send them';

  @override
  String get attachmentProblemMissing => 'This file no longer exists';

  @override
  String get attachmentProblemStale =>
      'Access to this file has expired. Add it again.';

  @override
  String get attachmentProblemNotShared =>
      'Meteor was not given access to this file. Drop it from a file manager or pick it again.';

  @override
  String get attachmentProblemPortalFailed =>
      'The files could not be received through the desktop portal. Try again or pick them instead.';

  @override
  String get attachmentProblemPermission => 'No permission to read this file';

  @override
  String get attachmentProblemFolder => 'Folders cannot be sent';

  @override
  String get attachmentProblemUnreadable => 'This file cannot be read';

  @override
  String get attachmentAddFailed => 'The attachments could not be added';

  @override
  String get attachmentPasteUnreadable =>
      'The copied image could not be read from the clipboard';

  @override
  String get attachmentPasteUndecodable =>
      'The copied image is damaged or in an unsupported format';

  @override
  String get attachmentPasteUnencodable =>
      'The copied image could not be converted for sending';

  @override
  String get transferPreparingUpload => 'Waiting to upload…';

  @override
  String get transferPreparingDownload => 'Starting download…';

  @override
  String get transferEncrypting => 'Encrypting…';

  @override
  String get transferUploading => 'Uploading…';

  @override
  String get transferSending => 'Sending…';

  @override
  String get transferDownloading => 'Downloading…';

  @override
  String get transferDecrypting => 'Decrypting…';

  @override
  String get transferSaving => 'Saving…';

  @override
  String get transferSent => 'Sent';

  @override
  String get transferSaved => 'Saved';

  @override
  String get transferCancelled => 'Cancelled';

  @override
  String get transferWaitingToRetry =>
      'Upload interrupted, retrying automatically…';

  @override
  String get transferUploadFailed => 'Upload failed';

  @override
  String get transferDownloadFailed => 'Download failed';

  @override
  String transferBytesOfTotal(String transferred, String total) {
    return '$transferred of $total';
  }

  @override
  String get transferFailureNetwork => 'No connection to the server';

  @override
  String get transferFailureTimeout => 'The server took too long to respond';

  @override
  String get transferFailureRateLimited => 'The server is limiting requests';

  @override
  String get transferFailureForbidden => 'Not allowed by the server';

  @override
  String get transferFailureSignedOut => 'Signed out, sign in again';

  @override
  String get transferFailureNotFound => 'The file is no longer on the server';

  @override
  String get transferFailureTooLarge => 'The file is too large for the server';

  @override
  String get transferFailureServer => 'Server error';

  @override
  String get transferFailureUnsupported => 'The server doesn\'t support this';

  @override
  String get transferFailureInvalid => 'The server did not accept the request';

  @override
  String get transferFailureDecryption =>
      'The file is damaged or could not be decrypted';

  @override
  String get transferFailureSaveDenied =>
      'The chosen location cannot be written to';

  @override
  String get transferFailureStorageFull => 'Not enough storage space';

  @override
  String get transferFailureFileChanged => 'The file changed or is gone';

  @override
  String get transferFailureUnknown => 'Something went wrong';

  @override
  String get transferCancel => 'Cancel';

  @override
  String get transferRetry => 'Retry';

  @override
  String get transferDismiss => 'Remove from list';

  @override
  String get transfersTitle => 'Transfers';

  @override
  String transfersButtonTooltip(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Transfers, $count running',
      one: 'Transfers, 1 running',
      zero: 'Transfers',
    );
    return '$_temp0';
  }

  @override
  String get transfersEmpty => 'No uploads or downloads';

  @override
  String get transfersClearFinished => 'Clear finished';

  @override
  String transferFileFailedTapToRetry(String reason) {
    return '$reason, tap to try again';
  }

  @override
  String get messageFileSaveCancelled => 'Not saved';

  @override
  String get messageFileExporting => 'Saving…';

  @override
  String get avatarCropTitle => 'Crop avatar';

  @override
  String get avatarCropPreview => 'Avatar preview';

  @override
  String get avatarCropHint =>
      'Drag to reposition. Pinch, scroll or use the slider to zoom.';

  @override
  String get avatarCropAnimatedNote =>
      'Animated images are saved as a still of their first frame.';

  @override
  String get avatarCropZoomIn => 'Zoom in';

  @override
  String get avatarCropZoomOut => 'Zoom out';

  @override
  String avatarCropZoomValue(String zoom) {
    return 'Zoom $zoom×';
  }

  @override
  String messageVideoPlay(String fileName) {
    return 'Play video $fileName';
  }

  @override
  String get videoPlayerPreparing => 'Preparing the video…';

  @override
  String get videoPlayerLoadFailed => 'The video could not be loaded.';

  @override
  String get videoPlayerPlay => 'Play';

  @override
  String get videoPlayerPause => 'Pause';

  @override
  String get playbackMissingCodecsTitle =>
      'Codecs needed to play this are not installed';

  @override
  String playbackMissingCodecsList(String codecs) {
    return 'Missing: $codecs';
  }

  @override
  String get playbackInstallCodecsFlatpak =>
      'Install the codecs extension from Flathub, then try again:';

  @override
  String get playbackInstallCodecsSystem =>
      'Install the GStreamer plugins gst-libav, gst-plugins-good and gst-plugins-bad with your distribution\'s package manager, then try again.';

  @override
  String get playbackUnavailableTitle => 'Media playback is not available';

  @override
  String get playbackUnavailableBody =>
      'Meteor plays media with GStreamer, which could not be loaded. Install GStreamer with gst-plugins-base and gst-plugins-good, then restart Meteor.';

  @override
  String get playbackFailedTitle => 'This cannot be played here';

  @override
  String get playbackFailedBody => 'Download it to open it in another app.';

  @override
  String get playbackTooLargeTitle => 'Too large to play here';

  @override
  String get playbackTooLargeBody => 'Download it to play it in another app.';

  @override
  String get playbackDownload => 'Download';

  @override
  String identityWarningChanged(String name) {
    return '$name\'s identity has changed';
  }

  @override
  String identityWarningManyChanged(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members\' identities have changed',
      one: '1 member\'s identity has changed',
    );
    return '$_temp0';
  }

  @override
  String get identityWarningVerifiedHint =>
      'You had verified them. Verify them again, or accept the new identity if you trust it.';

  @override
  String get identityWarningPinnedHint =>
      'They may have reset their encryption identity.';

  @override
  String get identityWarningManyHint =>
      'Review each of them before you continue.';

  @override
  String get identityWarningVerificationRequested =>
      'Verification request sent. The warning goes away once they accept it and you compare emoji.';

  @override
  String get identityWarningVerifyAgain => 'Verify again';

  @override
  String get identityWarningAcknowledge => 'Got it';

  @override
  String get identityWarningReview => 'Review';

  @override
  String get identityWarningAcknowledgeFailed =>
      'Could not accept the new identity';

  @override
  String get userProfileWithdrawVerification => 'Withdraw verification';

  @override
  String userProfileWithdrawVerificationConfirm(String name) {
    return 'Withdraw your verification of $name? Their new identity will be treated as unverified, and messages held back for it can be sent again.';
  }

  @override
  String get userProfileWithdrawVerificationConfirmAction => 'Withdraw';

  @override
  String get userProfileWithdrawVerificationFailed =>
      'Could not withdraw the verification';

  @override
  String get memberIdentityVerified => 'Verified';

  @override
  String get memberIdentityChanged => 'Identity changed';

  @override
  String get memberIdentityAccept => 'Accept new identity';

  @override
  String get roomDetailsSecurity => 'Security & privacy';

  @override
  String get roomSecurityTitle => 'Security & privacy';

  @override
  String get roomSecurityLoadFailed => 'Could not load the security settings';

  @override
  String get roomSecurityReadOnly =>
      'You don\'t have permission to change these settings, but you can add addresses';

  @override
  String get roomSecurityAccessTitle => 'Who can join';

  @override
  String get roomSecurityJoinInvite => 'Invite only';

  @override
  String get roomSecurityJoinInviteHelp => 'Only invited people can join';

  @override
  String get roomSecurityJoinKnock => 'Ask to join';

  @override
  String get roomSecurityJoinKnockHelp =>
      'Anyone can ask to join; members decide whether to invite them';

  @override
  String get roomSecurityJoinSpaces => 'Space members';

  @override
  String get roomSecurityJoinSpacesHelp =>
      'Members of the spaces you choose can join without an invite';

  @override
  String roomSecurityJoinSpacesChosen(String spaces) {
    return 'Members of $spaces can join without an invite';
  }

  @override
  String get roomSecurityJoinKnockSpaces => 'Space members, or ask to join';

  @override
  String get roomSecurityJoinKnockSpacesHelp =>
      'Members of the chosen spaces can join without an invite; anyone else can ask to join';

  @override
  String roomSecurityJoinKnockSpacesChosen(String spaces) {
    return 'Members of $spaces can join without an invite; anyone else can ask to join';
  }

  @override
  String get roomSecurityJoinPublic => 'Anyone';

  @override
  String get roomSecurityJoinPublicHelp => 'Anyone who finds the room can join';

  @override
  String get roomSecurityJoinOther =>
      'This room uses a join rule Meteor doesn\'t know';

  @override
  String get roomSecurityChooseSpaces => 'Choose spaces';

  @override
  String get roomSecurityChooseSpacesHelp =>
      'Members of these spaces can join without an invite.';

  @override
  String get roomSecurityNoSpaces => 'You haven\'t joined any space yet.';

  @override
  String get roomSecurityJoinRuleFailed => 'Could not change who can join';

  @override
  String get roomSecurityHistoryTitle => 'Who can read history';

  @override
  String get roomSecurityHistoryShared =>
      'Members, including messages from before they joined';

  @override
  String get roomSecurityHistoryInvited =>
      'Members, from the moment they were invited';

  @override
  String get roomSecurityHistoryJoined =>
      'Members, from the moment they joined';

  @override
  String get roomSecurityHistoryWorldReadable => 'Anyone, even without joining';

  @override
  String get roomSecurityHistoryHelp =>
      'Changes only apply to messages sent from now on.';

  @override
  String get roomSecurityHistoryFailed =>
      'Could not change who can read history';

  @override
  String get roomSecurityEncryptionTitle => 'Encryption';

  @override
  String get roomSecurityEncryptionOn => 'End-to-end encrypted';

  @override
  String get roomSecurityEncryptionOnHelp =>
      'Messages can only be read by the members\' devices. Encryption can\'t be turned off.';

  @override
  String get roomSecurityEncryptionUnknown =>
      'Confirming whether the room is encrypted';

  @override
  String get roomSecurityEncryptionUnknownHelp =>
      'Encryption can be enabled once the homeserver confirms it\'s still off.';

  @override
  String get roomSecurityEncryptionEnable => 'Enable end-to-end encryption';

  @override
  String get roomSecurityEncryptionEnableHelp =>
      'Once enabled, encryption can\'t be turned off.';

  @override
  String get roomSecurityEncryptionConfirmTitle => 'Enable encryption?';

  @override
  String get roomSecurityEncryptionConfirmBody =>
      'Once enabled, encryption for this room can\'t be turned off.\n\nOnly the members\' devices will be able to read new messages. Bridges and bots that don\'t support encryption will stop working, and messages can\'t be found by searching on the server.\n\nPeople who join later can\'t read earlier messages unless someone shares the keys with them.';

  @override
  String get roomSecurityEncryptionConfirm => 'Enable encryption';

  @override
  String get roomSecurityEncryptionFailed => 'Could not enable encryption';

  @override
  String get roomSecurityDirectoryTitle => 'Room directory';

  @override
  String get roomSecurityDirectoryPublish => 'Publish in the room directory';

  @override
  String roomSecurityDirectoryPublishHelp(String server) {
    return 'People can find this room by searching the directory of $server';
  }

  @override
  String get roomSecurityDirectoryUnknown =>
      'Couldn\'t check whether the room is published';

  @override
  String get roomSecurityDirectoryFailed =>
      'Could not change the room directory listing';

  @override
  String get roomSecurityAddressesTitle => 'Addresses';

  @override
  String get roomSecurityAddressesEmpty => 'This room has no address yet';

  @override
  String roomSecurityAddressesUnknown(String server) {
    return 'Couldn\'t load the addresses on $server';
  }

  @override
  String get roomSecurityMainAddress => 'Main address';

  @override
  String get roomSecurityMakeMainAddress => 'Make main address';

  @override
  String roomSecurityAddressActions(String address) {
    return 'Actions for $address';
  }

  @override
  String get roomSecurityMainAddressFailed =>
      'Could not change the main address';

  @override
  String roomSecurityRemoveAddressFailed(String address) {
    return 'Could not remove $address';
  }

  @override
  String get roomSecurityAddAddress => 'Add address';

  @override
  String get roomSecurityAddressLabel => 'Address';

  @override
  String get roomSecurityAddressMalformed =>
      'Addresses can\'t contain spaces, # or :';

  @override
  String get roomSecurityAddressTaken => 'This address is already in use';

  @override
  String get roomSecurityAddAddressFailed => 'Could not add the address';

  @override
  String roomSecurityAddedNotMain(String address) {
    return '$address was added but couldn\'t be made the main address';
  }

  @override
  String get roomSecurityAdd => 'Add';

  @override
  String get roomDetailsRoles => 'Roles & permissions';

  @override
  String get rolesTitle => 'Roles & permissions';

  @override
  String get rolesLoadFailed => 'Could not load the roles and permissions';

  @override
  String get rolesReadOnly =>
      'You don\'t have permission to change roles or permissions';

  @override
  String get rolesAdminsTitle => 'Admins';

  @override
  String get rolesModeratorsTitle => 'Moderators';

  @override
  String get rolesNoAdmins => 'No admins';

  @override
  String get rolesNoModerators => 'No moderators';

  @override
  String get rolesMembersLoadFailed =>
      'Could not load the admins and moderators';

  @override
  String get rolesYou => 'You';

  @override
  String rolesMemberActions(String name) {
    return 'Role actions for $name';
  }

  @override
  String get rolesRemoveRole => 'Remove role';

  @override
  String rolesRemoveRoleFailed(String name) {
    return 'Could not remove the role of $name';
  }

  @override
  String get rolesRemoveOwnRoleTitle => 'Remove your own role?';

  @override
  String get rolesRemoveOwnRoleBody =>
      'You will become a member. You cannot undo this yourself: only someone with a higher role can give it back.';

  @override
  String get rolesLosePermissionsWarning =>
      'You will no longer be able to change roles and permissions in this room.';

  @override
  String get rolesRemoveOwnRoleConfirm => 'Remove my role';

  @override
  String get rolesPermissionsHelp =>
      'Choose the lowest role that can do each of these.';

  @override
  String get rolesMessagesTitle => 'Messages and content';

  @override
  String get rolesMembershipTitle => 'Member moderation';

  @override
  String get rolesDetailsTitle => 'Room details';

  @override
  String get rolesSettingsTitle => 'Room settings';

  @override
  String get rolesActionSendMessages => 'Send messages';

  @override
  String get rolesActionRedactOthers => 'Delete messages from others';

  @override
  String get rolesActionPinMessages => 'Pin messages';

  @override
  String get rolesActionNotifyRoom => 'Notify the whole room (@room)';

  @override
  String get rolesActionInvite => 'Invite people';

  @override
  String get rolesActionKick => 'Remove people';

  @override
  String get rolesActionBan => 'Ban people';

  @override
  String get rolesActionChangeName => 'Change the room name';

  @override
  String get rolesActionChangeTopic => 'Change the topic';

  @override
  String get rolesActionChangeAvatar => 'Change the room avatar';

  @override
  String get rolesActionChangeJoinRule => 'Change who can join';

  @override
  String get rolesActionChangeHistoryVisibility =>
      'Change who can read the history';

  @override
  String get rolesActionEnableEncryption => 'Enable encryption';

  @override
  String get rolesActionChangePowerLevels => 'Change roles and permissions';

  @override
  String get rolesActionChangeOtherSettings => 'Change other settings';

  @override
  String rolesCustomLevel(int level) {
    return 'Custom ($level)';
  }

  @override
  String get rolesAboveOwnRole => 'Needs a higher role than yours';

  @override
  String rolesThresholdFailed(String permission) {
    return 'Could not change “$permission”';
  }

  @override
  String get knockRequestsTitle => 'Requests to join';

  @override
  String get knockRequestsEmpty => 'No pending requests to join';

  @override
  String knockRequestsPendingCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count pending',
      one: '1 pending',
    );
    return '$_temp0';
  }

  @override
  String get knockRequestsAccept => 'Accept';

  @override
  String get knockRequestsDecline => 'Decline';

  @override
  String get knockRequestsDeclineAndBan => 'Decline and ban';

  @override
  String knockRequestsAcceptFailed(String name) {
    return 'Could not accept $name\'s request';
  }

  @override
  String knockRequestsDeclineFailed(String name) {
    return 'Could not decline $name\'s request';
  }

  @override
  String knockRequestsBanFailed(String name) {
    return 'Could not decline and ban $name';
  }

  @override
  String get knockRequestsNoLongerPending =>
      'The request was withdrawn or already answered';

  @override
  String knockRequestsDeclineTitle(String name) {
    return 'Decline $name\'s request?';
  }

  @override
  String get knockRequestsDeclineDescription =>
      'They can ask to join again later.';

  @override
  String knockRequestsBanTitle(String name) {
    return 'Decline and ban $name?';
  }

  @override
  String get knockRequestsBanDescription =>
      'They can neither join nor ask to join again until they are unbanned.';

  @override
  String get knockRequestsReasonHelp =>
      'Visible to them and to the room\'s members';

  @override
  String knockRequestsBannerOne(String name) {
    return '$name asks to join this room';
  }

  @override
  String knockRequestsBannerMany(int count) {
    return '$count people ask to join this room';
  }

  @override
  String get knockRequestsView => 'View';

  @override
  String get knockRequestsDismiss => 'Dismiss';

  @override
  String knockDialogTitle(String roomName) {
    return 'Ask to join $roomName';
  }

  @override
  String get knockDialogDescription =>
      'The room\'s members decide whether to let you in. Until then you can withdraw the request.';

  @override
  String get knockDialogReason => 'Message (optional)';

  @override
  String get knockDialogReasonHelp => 'Visible to the room\'s members';

  @override
  String get knockDialogSend => 'Send request';

  @override
  String get knockFailed => 'Could not ask to join';

  @override
  String get knockPending => 'Request sent, waiting for approval';

  @override
  String get knockAccepted => 'Your request was accepted';

  @override
  String get knockDeclined => 'Your request was declined';

  @override
  String get knockBanned => 'You are banned from this room';

  @override
  String get knockWithdraw => 'Withdraw';

  @override
  String get knockWithdrawFailed => 'Could not withdraw the request';

  @override
  String get knockAskAgain => 'Ask again';

  @override
  String get newRoomJoinRule => 'Who can join';

  @override
  String get roomReplacedTitle => 'This room has been replaced';

  @override
  String get roomReplacedHint =>
      'Messages can no longer be sent here. The conversation continues in the new room.';

  @override
  String get roomReplacedOpen => 'Go to new room';

  @override
  String get roomReplacedJoinFailed => 'Could not join the new room';

  @override
  String get roomLeftTitle => 'You\'re no longer in this room';

  @override
  String get roomLeftHint =>
      'You left this room or were removed from it. Messages can no longer be sent here.';

  @override
  String get roomBannedTitle => 'You were banned from this room';

  @override
  String get roomBannedHint => 'Messages can no longer be sent here.';

  @override
  String get roomTileReplaced => 'Replaced by a new room';

  @override
  String get messageListPredecessorHint =>
      'This room continues an older conversation.';

  @override
  String get messageListOpenPredecessor => 'View older messages';

  @override
  String get roomDetailsUpgrade => 'Upgrade room';

  @override
  String roomDetailsUpgradeSubtitle(String version) {
    return 'Move to room version $version, recommended by your server';
  }

  @override
  String get roomUpgradeTitle => 'Upgrade this room?';

  @override
  String roomUpgradeVersions(String current, String target) {
    return 'Room version $current → $target';
  }

  @override
  String get roomUpgradeDescription =>
      'A new room is created with the same name, topic, avatar, aliases and permissions, and this room is closed: no one can send messages here any more. Members are not moved: each of them has to join the new room, which this room points them to. Its history stays here and can still be opened from the new room. This cannot be undone.';

  @override
  String get roomUpgradeConfirm => 'Upgrade';

  @override
  String get roomUpgradeFailed => 'Could not upgrade the room';

  @override
  String get messageReactionNameSeparator => ', ';

  @override
  String messageReactionNamesAndMore(String names, int count) {
    return '$names and $count more';
  }

  @override
  String messageReactionSendersTooltip(String names, String reaction) {
    return '$names reacted with $reaction';
  }

  @override
  String messageReactionChipLabel(String reaction, int count, String names) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count reactions',
      one: '1 reaction',
    );
    return '$reaction, $_temp0: $names';
  }

  @override
  String get messageReactionShowSenders => 'Show who reacted';

  @override
  String get messageReactions => 'Reactions';

  @override
  String messageReactionTab(String reaction, int count) {
    return '$reaction, $count';
  }

  @override
  String get chatRoomEditPollTitle => 'Edit poll';

  @override
  String get chatRoomEditPollHasVotes =>
      'Someone has voted, so this poll can no longer be edited.';

  @override
  String get chatRoomEditPollEnded =>
      'This poll has ended and can no longer be edited.';

  @override
  String get chatRoomEditPollFailed => 'Failed to edit poll';

  @override
  String get chatRoomPollMaxSelections => 'Choices per voter';

  @override
  String get chatRoomPollMaxSelectionsDescription =>
      'How many options each voter can pick';

  @override
  String chatRoomPollMaxSelectionsValue(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: 'Up to $count choices',
      one: '1 choice',
    );
    return '$_temp0';
  }

  @override
  String get messagePollShowVoters => 'Voters';

  @override
  String messagePollChooseUpTo(int count) {
    return 'Choose up to $count';
  }

  @override
  String messagePollStatusWithChoices(String status, String choices) {
    return '$status · $choices';
  }

  @override
  String messagePollVotersTab(String answer, int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count votes',
      one: '1 vote',
    );
    return '$answer, $_temp0';
  }

  @override
  String get messagePollNoVoters => 'Nobody chose this option';

  @override
  String get chatBackgroundTitle => 'Chat background';

  @override
  String get chatBackgroundNone => 'None';

  @override
  String get chatBackgroundFollowAccount => 'Account default';

  @override
  String get chatBackgroundChooseImage => 'Choose image';

  @override
  String get chatBackgroundImageDimming => 'Image dimming';

  @override
  String get chatBackgroundImageFading => 'Image fading';

  @override
  String get chatBackgroundSolidColors => 'Solid colors';

  @override
  String get chatBackgroundGradients => 'Gradients';

  @override
  String get chatBackgroundImageUnreadable =>
      'Could not use this image as a background';

  @override
  String chatBackgroundGradientLabel(int number) {
    return 'Gradient $number';
  }

  @override
  String chatBackgroundSolidColorLabel(int number) {
    return 'Solid color $number';
  }

  @override
  String get qrScannerStarting => 'Starting the camera';

  @override
  String get qrScannerHint => 'Point the camera at a QR code';

  @override
  String get qrScannerSwitchCamera => 'Switch camera';

  @override
  String get qrScannerScanned => 'QR code read';

  @override
  String get qrScannerPermissionDenied => 'Camera access was denied';

  @override
  String get qrScannerPermissionDeniedHint =>
      'Allow Meteor to use the camera in your system settings, then try again.';

  @override
  String get qrScannerOpenSettings => 'Open settings';

  @override
  String get qrScannerNoCamera => 'No camera found';

  @override
  String get qrScannerNoCameraHint => 'Connect a camera, then try again.';

  @override
  String get qrScannerBusy => 'The camera is in use';

  @override
  String get qrScannerBusyHint =>
      'Another app or a call is using the camera. Close it, then try again.';

  @override
  String get qrScannerUnavailable => 'The camera can\'t be used here';

  @override
  String get qrScannerUnavailableHint =>
      'Scanning QR codes isn\'t available on this device yet.';

  @override
  String get qrScannerFailed => 'The camera stopped working';

  @override
  String get qrScannerFailedHint => 'Try again, or use another camera.';

  @override
  String get qrScannerDebugTitle => 'QR scanner (debug)';

  @override
  String get qrScannerDebugScanAgain => 'Scan again';

  @override
  String get notificationRulesTitle => 'Rules for this account';

  @override
  String get notificationRulesDescription =>
      'Saved on your homeserver, so they apply on all your devices and in other Matrix apps. A room\'s own setting comes first.';

  @override
  String get notificationRulesDirectChats => 'Direct chats';

  @override
  String get notificationRulesGroupChats => 'Group chats';

  @override
  String get notificationRulesMismatched =>
      'Encrypted and unencrypted chats differ. Tap to fix';

  @override
  String get notificationRulesMismatchedDescription =>
      'Encrypted and unencrypted chats are set differently, perhaps by another app. Choose one setting for both.';

  @override
  String get notificationRulesRoomMentions => '@room';

  @override
  String get notificationRulesRoomMentionsDescription =>
      'When someone notifies the whole room';

  @override
  String get notificationRulesInvites => 'Invitations';

  @override
  String get notificationRulesInvitesDescription =>
      'When someone invites you to a room';

  @override
  String get notificationRulesCalls => 'Calls';

  @override
  String get notificationRulesCallsDescription => 'When someone calls you';

  @override
  String get notificationRulesLoadFailed =>
      'Could not load the notification rules';

  @override
  String get notificationRulesSaveFailed =>
      'Could not change the notification rules';

  @override
  String get mediaPreviewShowImage => 'Show image';

  @override
  String get mediaPreviewShowVideo => 'Show video';

  @override
  String get mediaPreviewHidden => 'Media hidden';

  @override
  String get mediaPreviewSettingsTitle => 'Media previews';

  @override
  String get mediaPreviewShowGroup => 'Show images and videos';

  @override
  String get mediaPreviewAlways => 'Always';

  @override
  String get mediaPreviewAlwaysHelp => 'In every room';

  @override
  String get mediaPreviewPrivate => 'In private rooms';

  @override
  String get mediaPreviewPrivateHelp =>
      'In direct chats and rooms people join by invite or request. Elsewhere, tap to show.';

  @override
  String get mediaPreviewNever => 'Never';

  @override
  String get mediaPreviewNeverHelp => 'Tap an image or video to show it.';

  @override
  String get mediaPreviewOwnNote =>
      'Your own images and videos always show. These settings are kept in your account, so other apps you sign in to follow them too.';

  @override
  String get mediaPreviewInvitesGroup => 'Invites';

  @override
  String get mediaPreviewHideInviteAvatars => 'Hide avatars in invites';

  @override
  String get mediaPreviewHideInviteAvatarsHelp =>
      'Don\'t show the avatars of rooms and people that invite you';

  @override
  String get mediaPreviewSaveFailed => 'Could not change media previews';

  @override
  String get mediaPreviewLoadFailed => 'Could not load media preview settings';

  @override
  String get roomPreviewRecentMessages => 'Recent messages';

  @override
  String get roomPreviewJoinToTakePart => 'Join the room to take part.';

  @override
  String invitePreviewInvitedBy(String name) {
    return '$name invited you';
  }

  @override
  String get settingsDeveloperOptions => 'Developer options';

  @override
  String get settingsDeveloperOptionsSwitch => 'Use developer options';

  @override
  String get settingsDeveloperOptionsSwitchDescription =>
      'Turning them off also turns off the options below and hides this page';

  @override
  String get messageActionViewSource => 'View source';

  @override
  String get eventSourceTitle => 'Event source';

  @override
  String get eventSourceEventId => 'Event ID';

  @override
  String get eventSourceRoomId => 'Room ID';

  @override
  String get eventSourceSender => 'Sender';

  @override
  String get eventSourceTime => 'Time';

  @override
  String get eventSourceEvent => 'Event';

  @override
  String get eventSourceEncrypted => 'Encrypted event';

  @override
  String get eventSourceDecrypted => 'Decrypted event';

  @override
  String get eventSourceNotDecrypted => 'Not decrypted';

  @override
  String get eventSourceCopyJson => 'Copy JSON';

  @override
  String get eventSourceCopyEventId => 'Copy event ID';

  @override
  String get eventSourceJsonCopied => 'JSON copied';

  @override
  String get eventSourceEventIdCopied => 'Event ID copied';

  @override
  String get eventSourceLoadFailed => 'Could not load the event';

  @override
  String get eventSourceMissingKey =>
      'This device does not have the key of this message.';

  @override
  String eventSourceMissingKeyOfSession(String sessionId) {
    return 'This device does not have the key of this message\'s session $sessionId.';
  }

  @override
  String eventSourceWithheld(String code) {
    return 'The sender\'s device withheld the key ($code).';
  }

  @override
  String get eventSourceUnknownMessageIndex =>
      'The key on this device only opens later messages of this session.';

  @override
  String get eventSourceMalformedEvent => 'The encrypted event is malformed.';

  @override
  String get eventSourceDecryptionFailed =>
      'The key on this device does not open this message.';

  @override
  String get eventSourceInvalidPayload =>
      'The decrypted content is not a valid event.';

  @override
  String get eventSourceMismatchedIdentityKeys =>
      'The key came from a device other than the one it names as its sender.';

  @override
  String get eventSourceSenderNotTrusted =>
      'The sender is not trusted enough for this message to be decrypted.';

  @override
  String get eventSourceRedacted =>
      'The message was deleted, which removed its ciphertext.';

  @override
  String get eventSourceUnknownFailure =>
      'Decrypting failed for an unknown reason.';

  @override
  String get shareTitle => 'Share to';

  @override
  String get shareSearchHint => 'Search chats';

  @override
  String get shareRecentChats => 'Recent chats';

  @override
  String get shareSearchResults => 'Results';

  @override
  String get shareNoChats => 'No chats you can send to';

  @override
  String get shareNoMatchingChats => 'No matching chats';

  @override
  String get shareDirectChat => 'Direct chat';

  @override
  String shareMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count members',
      one: '1 member',
    );
    return '$_temp0';
  }

  @override
  String shareFileCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files',
      one: '1 file',
    );
    return '$_temp0';
  }

  @override
  String shareUnreadableFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count files could not be read',
      one: '1 file could not be read',
    );
    return '$_temp0';
  }

  @override
  String get sharePreparing => 'Getting ready…';

  @override
  String get shareNothingToSend => 'Nothing of this can be sent';

  @override
  String get shareSignInNotice =>
      'Sign in to send what you shared with Meteor. It waits here until then.';

  @override
  String get shareDiscard => 'Discard';

  @override
  String get shareMessageHint => 'Message';

  @override
  String get shareSendFailed => 'Could not send';

  @override
  String get shareNeedsSignInTitle => 'Not signed in';

  @override
  String get shareNeedsSignIn => 'Sign in to Meteor first, then share again.';

  @override
  String get shareLoadingChats => 'Loading chats…';

  @override
  String get shareChatsUnavailable => 'Couldn\'t load chats';

  @override
  String shareSendingTo(String name) {
    return 'Sending to $name';
  }

  @override
  String shareSendingCount(int current, int total) {
    return '$current of $total';
  }

  @override
  String get shareCancelling => 'Cancelling';

  @override
  String get shareCancelledTitle => 'Sending cancelled';

  @override
  String get shareItemSent => 'Sent';

  @override
  String get shareItemNotSent => 'Not sent';

  @override
  String shareSentSoFar(int sent, int total) {
    return '$sent of $total sent. What was sent stays in the chat.';
  }

  @override
  String get callShareScreen => 'Share screen';

  @override
  String get callStopScreenShare => 'Stop sharing';

  @override
  String get callSharingScreen => 'Sharing your screen';

  @override
  String get callScreenShareFailed => 'Your screen could not be shared.';

  @override
  String get callScreenShareDenied =>
      'Meteor may not record the screen, so it cannot be shared.';

  @override
  String get callOpenScreenRecordingSettings => 'Open System Settings';

  @override
  String callScreenShareOf(String name) {
    return '$name\'s screen';
  }

  @override
  String get callTileScreenShare => 'Shared screen';

  @override
  String get callShowEveryone => 'Show everyone';

  @override
  String get callShowScreenShare => 'Show shared screen';

  @override
  String get callScreenSharePickerTitle => 'Share your screen';

  @override
  String get callScreenShareScreens => 'Screens';

  @override
  String get callScreenShareWindows => 'Windows';

  @override
  String callScreenShareScreen(int number) {
    return 'Screen $number';
  }

  @override
  String get callScreenShareNoSources =>
      'There is no screen or window to share.';

  @override
  String get callScreenShareSourcesFailed =>
      'The screens and windows could not be listed.';

  @override
  String get qrLoginSignInEntry => 'Sign in with QR code';

  @override
  String get qrLoginLetInEntry => 'Sign in another device';

  @override
  String get qrLoginLetInEntrySubtitle =>
      'Use a QR code to sign in a new device with this one';

  @override
  String get qrLoginScanSignedInDevice =>
      'On a device that is already signed in, choose to sign in another device, and scan the QR code it shows.';

  @override
  String get qrLoginScanNewDevice =>
      'On the new device, choose to sign in with a QR code, and scan the code it shows.';

  @override
  String get qrLoginShowToSignedInDevice =>
      'Scan this code with a device that is already signed in, after choosing to sign in another device there.';

  @override
  String get qrLoginShowToNewDevice =>
      'Scan this code with the device you want to sign in.';

  @override
  String get qrLoginQrCodeLabel => 'QR code for signing in';

  @override
  String get qrLoginShowInstead => 'Show a QR code instead';

  @override
  String get qrLoginScanInstead => 'Scan a QR code instead';

  @override
  String get qrLoginNotALoginCode => 'This is not a QR code for signing in.';

  @override
  String get qrLoginCodeOfNewDevice =>
      'This code is from a device that is signing in as well. Scan the code of a signed-in device.';

  @override
  String get qrLoginCodeOfSignedInDevice =>
      'This code is from a signed-in device. Scan the code the new device shows.';

  @override
  String get qrLoginConnecting => 'Connecting…';

  @override
  String get qrLoginEnterCheckCode =>
      'Enter the two-digit code the other device shows.';

  @override
  String get qrLoginCheckCodeLabel => 'Check code';

  @override
  String get qrLoginCheckCodeHint =>
      'Enter it on the other device when it asks.';

  @override
  String get qrLoginUserCodeLabel => 'Confirmation code';

  @override
  String get qrLoginUserCodeHint =>
      'Your account\'s page opens on the other device. Enter this code there if it asks for one, and approve only if a code it shows is this one.';

  @override
  String get qrLoginWaitingForOtherDevice => 'Waiting for the other device…';

  @override
  String get qrLoginApproveOnAccountPage =>
      'Approve the new device on your account\'s page. If the page asks for a code, enter the one the new device shows; if it shows a code, make sure it is the same.';

  @override
  String get qrLoginOpenAccountPageAgain => 'Open the page again';

  @override
  String get qrLoginSigningIn => 'Signing in…';

  @override
  String get qrLoginSettingUpNewDevice => 'Setting up the new device…';

  @override
  String get qrLoginSignedInTitle => 'Signed in';

  @override
  String get qrLoginLetInDoneTitle => 'The new device is signed in';

  @override
  String get qrLoginLetInDoneMessage =>
      'It is verified and can read your encrypted messages.';

  @override
  String get qrLoginFailedTitle => 'Could not sign in with the QR code';

  @override
  String get qrLoginCancelled => 'The sign-in was cancelled.';

  @override
  String get qrLoginOtherDeviceCancelled =>
      'The other device cancelled the sign-in.';

  @override
  String get qrLoginDeclined => 'The new device was not approved.';

  @override
  String get qrLoginExpired => 'The sign-in took too long and has expired.';

  @override
  String get qrLoginInsecure =>
      'The connection between the two devices could not be secured. Make sure nobody else can see the code, and try again.';

  @override
  String get qrLoginWrongCheckCode => 'The check code did not match.';

  @override
  String get qrLoginUnsupported =>
      'The homeserver or the other device does not support signing in this way.';

  @override
  String get qrLoginDeviceAlreadyExists =>
      'The new device is already signed in.';

  @override
  String get qrLoginDeviceNotFound =>
      'The new device did not show up in your account.';

  @override
  String get qrLoginCannotOpenAccountPage =>
      'Your account\'s page could not be opened.';

  @override
  String get qrLoginNotVerified =>
      'This device is not verified, so it cannot pass your encryption keys on. Verify it first.';

  @override
  String get qrLoginOtherDeviceFailed =>
      'Something went wrong on the other device.';

  @override
  String get appLockTitle => 'App lock';

  @override
  String get appLockEnable => 'Lock Meteor with a PIN';

  @override
  String appLockEnableDescription(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other:
          'Meteor asks for the PIN when it is opened, and after $minutes minutes in the background.',
      one: 'Meteor asks for the PIN when it is opened, and after 1 minute in the background.',
    );
    return '$_temp0';
  }

  @override
  String get appLockChangePin => 'Change PIN';

  @override
  String get appLockSetPin => 'Set PIN';

  @override
  String appLockUnlockWith(String method) {
    return 'Unlock with $method';
  }

  @override
  String get appLockBiometrics => 'fingerprint or face';

  @override
  String appLockAttemptsNote(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other:
          'After $attempts wrong PINs in a row, Meteor signs out of every account on this device.',
      one: 'After 1 wrong PIN, Meteor signs out of every account on this device.',
    );
    return '$_temp0 Sync and notifications go on while Meteor is locked.';
  }

  @override
  String get appLockDisableTitle => 'Turn off app lock?';

  @override
  String get appLockDisableMessage =>
      'Meteor will open without asking for a PIN.';

  @override
  String get appLockDisableConfirm => 'Turn off';

  @override
  String get appLockDisable => 'Turn off app lock';

  @override
  String get appLockEnterCurrentPin => 'Enter your current PIN';

  @override
  String get appLockSaveFailed => 'The app lock could not be saved.';

  @override
  String appLockBiometricsFailed(String method) {
    return 'Could not confirm it is you with $method.';
  }

  @override
  String appLockChoosePin(int digits) {
    String _temp0 = intl.Intl.pluralLogic(
      digits,
      locale: localeName,
      other: 'Choose a PIN of $digits digits',
    );
    return '$_temp0';
  }

  @override
  String get appLockConfirmPin => 'Enter the PIN again';

  @override
  String get appLockPinMismatch => 'The PINs did not match. Start again.';

  @override
  String get appLockPinTooEasy =>
      'This PIN is too easy to guess. Choose another.';

  @override
  String get appLockEnterPin => 'Enter your PIN';

  @override
  String appLockWrongPin(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other: 'Wrong PIN. $attempts attempts left.',
      one: 'Wrong PIN. 1 attempt left.',
    );
    return '$_temp0';
  }

  @override
  String appLockAttemptsLeft(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other: '$attempts attempts left.',
      one: '1 attempt left.',
    );
    return '$_temp0';
  }

  @override
  String appLockPinProgress(int entered, int digits) {
    return '$entered of $digits digits entered';
  }

  @override
  String get appLockDeleteDigit => 'Delete digit';

  @override
  String get appLockForgotPin => 'Forgot PIN?';

  @override
  String get appLockForgotPinMessage =>
      'Meteor can only be opened without the PIN by signing out of every account on this device. After signing in again you can set a new PIN.';

  @override
  String get appLockSignOut => 'Sign out';

  @override
  String get appLockSigningOut => 'Signing out of every account…';

  @override
  String get appLockSignOutFailed => 'Signing out did not finish.';

  @override
  String get appLockSignOutRetry => 'Try again';

  @override
  String get appLockOpenApp => 'Too many wrong PINs. Open Meteor to go on.';

  @override
  String get appLockOpenAppToSignOut =>
      'Signing out did not finish. Open Meteor to go on.';

  @override
  String get appLockStorageNotWritable =>
      'Can\'t write to device storage, so the PIN was not checked. Free up space and try again.';

  @override
  String get appLockUnlockReason => 'Unlock Meteor';

  @override
  String deletedMessagesRun(int count) {
    return '$count deleted messages';
  }

  @override
  String deletedMessagesRunBy(int count, String name) {
    return '$name deleted $count messages';
  }

  @override
  String deletedMessagesRunByYou(int count) {
    return 'You deleted $count messages';
  }

  @override
  String get roomListCalls => 'Calls';

  @override
  String get callsSearchHint => 'Search calls';

  @override
  String get callsFilterAll => 'All';

  @override
  String get callsFilterMissed => 'Missed';

  @override
  String get callsOngoing => 'Ongoing';

  @override
  String callsOngoingKind(String kind, int count) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Video call',
      'other': 'Voice call',
    });
    String _temp1 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count people',
      one: '1 person',
    );
    return '$_temp0 · $_temp1';
  }

  @override
  String get callsJoin => 'Join';

  @override
  String callsIncoming(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Incoming video call',
      'other': 'Incoming voice call',
    });
    return '$_temp0';
  }

  @override
  String callsOutgoing(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': 'Outgoing video call',
      'other': 'Outgoing voice call',
    });
    return '$_temp0';
  }

  @override
  String callsPeople(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count people',
      one: '1 person',
    );
    return '$_temp0';
  }

  @override
  String callsMergedCount(int count) {
    return '($count)';
  }

  @override
  String get callsCallBack => 'Call back';

  @override
  String get callsCallBackVoice => 'Call back (voice)';

  @override
  String get callsCallBackVideo => 'Call back (video)';

  @override
  String get callsOpenRoom => 'Open room';

  @override
  String get callsRemove => 'Remove from call log';

  @override
  String get callsEmptyTitle => 'No calls yet';

  @override
  String get callsEmptyBody =>
      'Your incoming, outgoing and missed calls show up here. Calls from before you signed in on this device don\'t.';

  @override
  String get callsNoMissed => 'No missed calls';

  @override
  String get callsNoMatches => 'No calls match';

  @override
  String get callsLoadFailed => 'Couldn\'t load the call log';

  @override
  String get callsStartCall => 'Start a call';

  @override
  String get startCallSearchHint => 'Search people and groups';

  @override
  String get startCallPrompt =>
      'Pick someone to call, or a group to start a group call in.';

  @override
  String get startCallChats => 'Chats';

  @override
  String get startCallPeople => 'People';

  @override
  String get startCallVoice => 'Voice call';

  @override
  String get startCallVideo => 'Video call';

  @override
  String get startCallFailed => 'Couldn\'t start the call';
}

/// The translations for Chinese, using the Han script (`zh_Hans`).
class AppLocalizationsZhHans extends AppLocalizationsZh {
  AppLocalizationsZhHans() : super('zh_Hans');

  @override
  String get ok => '确定';

  @override
  String get cancel => '取消';

  @override
  String get close => '关闭';

  @override
  String get errorNetwork => '网络连接不可用';

  @override
  String get errorTimeout => '请求超时';

  @override
  String get errorRateLimited => '操作过于频繁，请稍后再试';

  @override
  String get errorForbidden => '没有权限';

  @override
  String get errorUserDeactivated => '此账号已被停用';

  @override
  String get errorUserLocked => '此账号已被服务器锁定';

  @override
  String get errorLoginCancelled => '已在浏览器中取消登录';

  @override
  String get errorNotFound => '找不到对应的内容';

  @override
  String get errorSessionEnded => '已退出登录';

  @override
  String get errorTooLarge => '文件太大';

  @override
  String get errorUnsupported => '服务器不支持此功能';

  @override
  String get errorServer => '服务器出错';

  @override
  String get errorInvalid => '请求无效';

  @override
  String get errorAddressInUse => '该地址已被使用';

  @override
  String get errorInvalidServerAddress =>
      '这看起来不是服务器地址。请输入 example.org 这样的名称，或 https://matrix.example.org 这样的 URL';

  @override
  String get errorServerNotFound => '找不到此服务器。请检查地址和网络连接';

  @override
  String get errorNotMatrixServer => '此地址上有服务器，但它不是 Matrix 主服务器';

  @override
  String get errorInsecureDiscovery => '服务器是通过 HTTPS 找到的，但它指定的主服务器不使用 HTTPS';

  @override
  String get errorSyncKeepsFailing => '可以连接到主服务器，但同步一直失败';

  @override
  String get errorIncorrectPassword => '密码不正确';

  @override
  String get errorAccountExists => '该账号已登录';

  @override
  String get errorAccountInUse => '该账号已在另一个 Meteor 窗口中打开';

  @override
  String get errorWrongAccount => '这不是要重新登录的账号。';

  @override
  String get errorRefreshTokensRequired => '此服务器要求使用刷新令牌，Meteor 的密码登录暂不支持。';

  @override
  String get errorUnknown => '出现了问题';

  @override
  String errorWithReason(String action, String reason) {
    return '$action：$reason';
  }

  @override
  String get save => '保存';

  @override
  String get delete => '删除';

  @override
  String get remove => '移除';

  @override
  String get retry => '重试';

  @override
  String get copy => '复制';

  @override
  String get edit => '编辑';

  @override
  String get done => '完成';

  @override
  String get settingsLanguage => '语言';

  @override
  String get settingsLanguageFollowSystem => '跟随系统';

  @override
  String get yesterday => '昨天';

  @override
  String get presenceOnline => '在线';

  @override
  String get presenceIdle => '离开';

  @override
  String get presenceOffline => '离线';

  @override
  String presenceWithStatusMessage(String presence, String statusMessage) {
    return '$presence · $statusMessage';
  }

  @override
  String get presenceLastSeenJustNow => '刚刚在线';

  @override
  String presenceLastSeenMinutesAgo(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other: '$minutes 分钟前在线',
    );
    return '$_temp0';
  }

  @override
  String presenceLastSeenHoursAgo(int hours) {
    String _temp0 = intl.Intl.pluralLogic(
      hours,
      locale: localeName,
      other: '$hours 小时前在线',
    );
    return '$_temp0';
  }

  @override
  String get presenceLastSeenYesterday => '昨天在线';

  @override
  String presenceLastSeenDaysAgo(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days 天前在线',
    );
    return '$_temp0';
  }

  @override
  String get presenceLastSeenOverAMonthAgo => '一个多月前在线';

  @override
  String get formattingBold => '粗体';

  @override
  String get formattingItalic => '斜体';

  @override
  String get formattingUnderline => '下划线';

  @override
  String get formattingStrikethrough => '删除线';

  @override
  String get formattingMonospace => '等宽';

  @override
  String get formattingSpoiler => '剧透';

  @override
  String get formattingLink => '链接';

  @override
  String get formattingQuote => '引用';

  @override
  String get formattingClear => '清除格式';

  @override
  String formattingActionTooltip(String action, String shortcut) {
    return '$action（$shortcut）';
  }

  @override
  String get formattingFormatMenuItem => '格式';

  @override
  String get formattingInvalidUrl => '请输入有效的 URL';

  @override
  String get formattingEditLink => '编辑链接';

  @override
  String get formattingAddLink => '添加链接';

  @override
  String get formattingUrlLabel => 'URL';

  @override
  String get formattingApplyLink => '应用';

  @override
  String get clearSearch => '清除搜索';

  @override
  String get forwardTitle => '转发';

  @override
  String get forwardSearchHint => '搜索聊天';

  @override
  String get forwardRecentChats => '最近聊天';

  @override
  String get forwardSearchResults => '搜索结果';

  @override
  String forwardSkippedMessages(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '有 $count 条消息无法转发。',
    );
    return '$_temp0';
  }

  @override
  String forwardResultWithSkipped(String summary, String skippedNote) {
    return '$summary$skippedNote';
  }

  @override
  String forwardedToChat(String chat) {
    return '已转发到 $chat。';
  }

  @override
  String forwardedToChats(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '已转发到 $count 个聊天。',
    );
    return '$_temp0';
  }

  @override
  String forwardFailed(String chats) {
    return '无法转发到 $chats';
  }

  @override
  String forwardFailedWithReason(String chats, String error) {
    return '无法转发到 $chats：$error';
  }

  @override
  String get forwardFailedGeneric => '转发失败';

  @override
  String forwardPartiallyFailed(int total, int forwarded, String failedChats) {
    String _temp0 = intl.Intl.pluralLogic(
      total,
      locale: localeName,
      other: '已转发到 $forwarded/$total 个聊天。无法转发到 $failedChats。',
    );
    return '$_temp0';
  }

  @override
  String get forwardChatListSeparator => '、';

  @override
  String forwardMessageCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 条消息',
    );
    return '$_temp0';
  }

  @override
  String get forwardYourMessage => '你的消息';

  @override
  String forwardMessageFrom(String sender) {
    return '来自 $sender 的消息';
  }

  @override
  String forwardPreviewWithSender(String sender, String preview) {
    return '$sender：$preview';
  }

  @override
  String forwardRemoveChat(String chat) {
    return '移除 $chat';
  }

  @override
  String get forwardDirectChat => '私聊';

  @override
  String forwardMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String forwardToChats(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '转发到 $count 个聊天',
    );
    return '$_temp0';
  }

  @override
  String get forwardInProgress => '正在转发…';

  @override
  String get forwardNoMatchingChats => '没有匹配的聊天';

  @override
  String get forwardNoChats => '暂无可转发的聊天';

  @override
  String get roomDetailsTitle => '房间详情';

  @override
  String get roomDetailsLoadFailed => '无法加载房间详情';

  @override
  String get roomDetailsNicknameSaveFailed => '无法保存昵称';

  @override
  String get roomDetailsYouInThisRoom => '你在此房间';

  @override
  String get roomDetailsRoomSection => '房间';

  @override
  String get roomDetailsDirectUserSection => '聊天对象';

  @override
  String get roomDetailsMembers => '成员';

  @override
  String roomDetailsMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String get roomDetailsInviteUsers => '邀请用户';

  @override
  String get roomDetailsCopyLink => '复制房间链接';

  @override
  String get roomDetailsMedia => '媒体';

  @override
  String get roomMediaTitle => '媒体';

  @override
  String get roomMediaEmpty => '此房间还没有图片或视频';

  @override
  String get roomMediaLoadFailed => '无法加载媒体';

  @override
  String roomMediaImageLabel(String name) {
    return '图片 $name';
  }

  @override
  String roomMediaVideoLabel(String name) {
    return '视频 $name';
  }

  @override
  String get roomDetailsEncrypted => '已加密';

  @override
  String get roomDetailsDirectChat => '私聊';

  @override
  String get roomDetailsMyNickname => '我在此房间的昵称';

  @override
  String get roomDetailsNicknameHint => '你的账号昵称';

  @override
  String get roomDetailsNicknameHelp => '仅在此房间中显示。留空则使用账号昵称。';

  @override
  String get roomDetailsClearNickname => '清除昵称';

  @override
  String get roomProfileEdit => '编辑房间资料';

  @override
  String get roomProfileEditTitle => '编辑房间资料';

  @override
  String get roomProfileName => '房间名称';

  @override
  String get roomProfileNameHelp => '留空则按成员显示房间名';

  @override
  String get roomProfileNameNotAllowed => '你在此房间的权限不能修改名称';

  @override
  String get roomProfileTopic => '主题';

  @override
  String get roomProfileTopicHelp => '留空即可移除主题';

  @override
  String get roomProfileTopicNotAllowed => '你在此房间的权限不能修改主题';

  @override
  String get roomProfileAvatarNotAllowed => '你在此房间的权限不能修改头像';

  @override
  String get roomProfileChangeAvatar => '选择头像';

  @override
  String get avatarChooseImage => '选择图片';

  @override
  String get avatarRemove => '移除头像';

  @override
  String get roomProfileDirectChatAvatarHint => '这是房间头像。对方设置了头像时，私聊仍显示对方的头像。';

  @override
  String get roomProfileSaving => '正在保存…';

  @override
  String get roomProfileNameSaveFailed => '无法修改房间名称';

  @override
  String get roomProfileTopicSaveFailed => '无法修改主题';

  @override
  String get roomProfileAvatarSaveFailed => '无法修改头像';

  @override
  String get roomProfileAvatarRemoveFailed => '无法移除头像';

  @override
  String roomProfileSaveForbidden(String action) {
    return '$action：你在此房间的权限已不允许此修改。已保留你的编辑内容。';
  }

  @override
  String membersUnbanFailed(String name) {
    return '无法解除对 $name 的封禁';
  }

  @override
  String get membersTitle => '成员';

  @override
  String get membersLoadFailed => '无法加载成员列表';

  @override
  String get membersInviteUsers => '邀请用户';

  @override
  String get membersRefresh => '刷新成员';

  @override
  String get membersSearchResults => '搜索结果';

  @override
  String get membersRoomMembers => '房间成员';

  @override
  String get membersBanned => '已封禁';

  @override
  String get membersLeft => '已离开';

  @override
  String membersMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String membersUserCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位用户',
    );
    return '$_temp0';
  }

  @override
  String membersPeopleInRoom(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '此房间共有 $count 人',
    );
    return '$_temp0';
  }

  @override
  String get membersJoined => '已加入';

  @override
  String get membersInvited => '已邀请';

  @override
  String get membersStaff => '管理人员';

  @override
  String get membersSearchHint => '搜索成员';

  @override
  String get membersUnban => '解除封禁';

  @override
  String get memberBadgeYou => '你';

  @override
  String get memberRoleCreator => '创建者';

  @override
  String get memberRoleAdmin => '管理员';

  @override
  String get memberRoleModerator => '协管员';

  @override
  String get memberRoleMember => '成员';

  @override
  String get membersLoading => '正在加载成员…';

  @override
  String get membersEmptyTitle => '未找到成员。';

  @override
  String get membersEmptyDescription => '此房间暂时没有可显示的活跃成员。';

  @override
  String membersNoMatches(String query) {
    return '没有与“$query”匹配的结果';
  }

  @override
  String get membersNoMatchesHint => '试试按昵称或 Matrix ID 搜索。';

  @override
  String membersUnbanTitle(String name) {
    return '解除对 $name 的封禁？';
  }

  @override
  String get membersUnbanDescription => '对方收到邀请或房间公开时，可以再次加入此房间。';

  @override
  String get membersActions => '成员操作';

  @override
  String get membersKick => '移出房间';

  @override
  String get membersRevokeInvite => '撤回邀请';

  @override
  String get membersBan => '封禁';

  @override
  String get membersChangeRole => '调整角色';

  @override
  String membersKickTitle(String name) {
    return '将 $name 移出房间？';
  }

  @override
  String get membersKickDescription => '对方收到邀请或房间公开时可以再次加入，已发送的消息会保留。';

  @override
  String get membersKickConfirm => '移出';

  @override
  String membersKickFailed(String name) {
    return '无法将 $name 移出房间';
  }

  @override
  String membersRevokeInviteTitle(String name) {
    return '撤回对 $name 的邀请？';
  }

  @override
  String get membersRevokeInviteDescription => '对方将无法再通过这次邀请加入房间。';

  @override
  String get membersRevokeInviteConfirm => '撤回';

  @override
  String membersRevokeInviteFailed(String name) {
    return '无法撤回对 $name 的邀请';
  }

  @override
  String membersBanTitle(String name) {
    return '封禁 $name？';
  }

  @override
  String get membersBanDescription => '对方会被移出房间，在解除封禁之前无法再次加入。';

  @override
  String membersBanFailed(String name) {
    return '无法封禁 $name';
  }

  @override
  String get membersReason => '原因（可选）';

  @override
  String get membersReasonHelp => '房间内所有人都能看到';

  @override
  String get membersApplying => '正在执行…';

  @override
  String membersActionForbidden(String action) {
    return '$action：你在此房间的权限已不允许此操作。';
  }

  @override
  String membersChangeRoleTitle(String name) {
    return '调整 $name 的角色';
  }

  @override
  String get membersChangeOwnRoleTitle => '调整你的角色';

  @override
  String membersRoleChangeFailed(String name) {
    return '无法调整 $name 的角色';
  }

  @override
  String get memberRoleCustom => '自定义等级';

  @override
  String memberRoleWithLevel(String role, int level) {
    return '$role（$level）';
  }

  @override
  String membersPowerLevel(int level) {
    return '权限等级 $level';
  }

  @override
  String get membersCustomLevel => '权限等级';

  @override
  String membersCustomLevelHelp(int max) {
    return '最高 $max';
  }

  @override
  String membersCustomLevelInvalid(int max) {
    return '请输入不高于 $max 的整数';
  }

  @override
  String get membersCustomLevelNotANumber => '请输入整数';

  @override
  String membersRoleChange(String from, String to) {
    return '$from → $to';
  }

  @override
  String get membersDemoteSelfWarning =>
      '你正在降低自己的角色。降级后你无法自行恢复，只有角色比你高的人才能把它调回来。';

  @override
  String membersPromoteToOwnLevelWarning(String name) {
    return '$name 将与你同级。之后你无法再调整对方的角色，也无法将其移出或封禁。';
  }

  @override
  String get userProfileVerificationRequestSent => '验证请求已发送';

  @override
  String get userProfileBlockTitle => '屏蔽此用户？';

  @override
  String userProfileBlockDescription(String name) {
    return '将忽略来自 $name 的消息和邀请。这不会把对方移出你们共同所在的房间。';
  }

  @override
  String get userProfileBlock => '屏蔽';

  @override
  String get userProfileUserBlocked => '已屏蔽该用户';

  @override
  String get userProfileUserUnblocked => '已取消屏蔽该用户';

  @override
  String get userProfileBlockFailed => '无法屏蔽该用户';

  @override
  String get userProfileUnblockFailed => '无法取消屏蔽该用户';

  @override
  String get userProfileVerificationRequestFailed => '无法发送验证请求';

  @override
  String get userProfileLoadBlockStateFailed => '无法加载屏蔽状态';

  @override
  String get userProfileMatrixIdCopied => '已复制 Matrix ID';

  @override
  String get userProfileTitle => '个人资料';

  @override
  String get userProfileCopyLink => '复制资料链接';

  @override
  String get userProfileUnblockUser => '取消屏蔽';

  @override
  String get userProfileBlockUser => '屏蔽用户';

  @override
  String get userProfileOpening => '正在打开…';

  @override
  String get userProfileMessage => '发消息';

  @override
  String get userProfileStartingVerification => '正在发起…';

  @override
  String get userProfileVerified => '已验证';

  @override
  String get userProfileVerify => '验证';

  @override
  String inviteSentTo(String userId) {
    return '已向 $userId 发送邀请';
  }

  @override
  String inviteFailed(String userId) {
    return '无法邀请 $userId';
  }

  @override
  String inviteToRoomTitle(String roomName) {
    return '邀请加入 $roomName';
  }

  @override
  String get inviteSearchHint => '@user:example.com 或昵称';

  @override
  String get inviteSearchEmpty => '搜索要邀请的 Matrix 用户。';

  @override
  String get composeEditingCaption => '编辑说明文字';

  @override
  String get composeEditingMessage => '编辑消息';

  @override
  String composeReplyingTo(String name) {
    return '回复 $name';
  }

  @override
  String get composeCancelEdit => '取消编辑';

  @override
  String get composeCancelReply => '取消回复';

  @override
  String get composeAttachMedia => '媒体';

  @override
  String get composeAttachCamera => '相机';

  @override
  String get composeAttachTakePhoto => '拍照';

  @override
  String get composeAttachRecordVideo => '录像';

  @override
  String get composeNoCameraApp => '没有可用的相机应用';

  @override
  String get composeAttachFile => '文件';

  @override
  String get composeAttachPoll => '投票';

  @override
  String get composeAttach => '添加附件';

  @override
  String composeSuggestionCount(int count) {
    return '$count 个建议';
  }

  @override
  String get composeCommandMe => '发送动作，例如“/me 挥手”';

  @override
  String get composeCommandShrug => '在消息前加上 ¯\\_(ツ)_/¯';

  @override
  String get composeCommandSpoiler => '将消息作为剧透发送';

  @override
  String get composeCommandMarkdown => '本条消息按 Markdown 格式发送';

  @override
  String get composeCommandPlain => '本条消息不按 Markdown 格式发送';

  @override
  String composeCommandSemanticLabel(String command, String description) {
    return '命令 $command：$description';
  }

  @override
  String get composeStickersAndEmoji => '贴纸和表情';

  @override
  String get composeEditMessageHint => '编辑消息';

  @override
  String get composeMessageHint => '输入消息';

  @override
  String get composeThreadReplyHint => '在讨论串中回复';

  @override
  String get composeRecording => '正在录音…';

  @override
  String get composeClearRecording => '删除录音';

  @override
  String get composeUnableToPlay => '无法播放';

  @override
  String get composeSaveEdit => '保存编辑';

  @override
  String get composeSendMessage => '发送消息';

  @override
  String get voiceRecordLabel => '语音消息';

  @override
  String get voiceRecordValueRecording => '正在录音';

  @override
  String get voiceRecordValueNotRecording => '未在录音';

  @override
  String get voiceRecordHintStart => '按住即可录音，或激活以开始录音。';

  @override
  String get voiceRecordTooltipStart => '录制语音消息';

  @override
  String get voiceRecordSlideToCancel => '左滑取消';

  @override
  String get voiceRecordReleaseToCancel => '松手取消';

  @override
  String get voiceRecordSlideUpToLock => '上滑锁定';

  @override
  String get voiceRecordCancel => '取消录音';

  @override
  String get voiceRecordPause => '暂停录音';

  @override
  String get voiceRecordResume => '继续录音';

  @override
  String get attachmentSendOriginal => '发送原图';

  @override
  String attachmentMetadataNotRemovable(String toggle) {
    return '这张图片里的位置等信息无法去除，现在还不能发送。要照原样发送（保留这些信息），请打开「$toggle」；不发这张图就点 × 移除。';
  }

  @override
  String get attachmentSendOriginalDescription => '保持原始大小，并保留位置等照片信息';

  @override
  String get attachmentSendOriginalVideo => '发送原视频';

  @override
  String get attachmentSendOriginalVideoDescription => '保留位置等拍摄信息';

  @override
  String get attachmentSendOriginalMedia => '发送原图和原视频';

  @override
  String get attachmentSendOriginalMediaDescription =>
      '图片保持原始大小，图片和视频都保留位置等拍摄信息';

  @override
  String attachmentVideoMetadataNotRemovable(String toggle) {
    return '这个视频里的位置等信息无法去除，现在还不能发送。要照原样发送（保留这些信息），请打开「$toggle」；不发这个视频就点 × 移除。';
  }

  @override
  String get chatRoomMarkAsSpoiler => '标记为剧透';

  @override
  String get chatRoomSpoilerDescription => '点按前保持模糊';

  @override
  String get chatRoomSend => '发送';

  @override
  String get chatRoomPngImageFileType => 'PNG 图片';

  @override
  String get chatRoomJumpTargetUnavailable => '无法加载这条消息';

  @override
  String get chatRoomJumpToLatest => '回到最新消息';

  @override
  String get chatRoomScrollToBottom => '滚动到底部';

  @override
  String chatRoomNewMessageCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 条新消息',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomJumpBack => '回到跳转前的位置';

  @override
  String get chatRoomMentionRoomDescription => '通知房间内所有人';

  @override
  String get chatRoomNextUnreadMention => '下一条未读提及';

  @override
  String chatRoomUnreadMentionCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 条未读提及',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomJumpToDate => '跳转到日期';

  @override
  String get chatRoomJumpToDateConfirm => '跳转';

  @override
  String get chatRoomJumpToDateUnsupported => '你的服务器不支持跳转到日期';

  @override
  String get chatRoomJumpToDateFailed => '无法跳转到该日期';

  @override
  String get chatRoomManyNewMessages => '超过 99 条新消息';

  @override
  String get chatRoomLoadPreviousFailed => '加载更早的消息失败';

  @override
  String get chatRoomLoadNewerFailed => '加载更新的消息失败';

  @override
  String get chatRoomOpenTimelineFailed => '无法打开聊天';

  @override
  String get chatRoomMessagesUnavailable => '无法加载消息';

  @override
  String get chatRoomReactionFailed => '无法更新表情回应';

  @override
  String get chatRoomVoteFailed => '投票失败';

  @override
  String get chatRoomEndPollTitle => '结束投票？';

  @override
  String get chatRoomEndPollMessage => '结束后将无法继续投票。若投票设置了隐藏结果，结果将在结束后公开。';

  @override
  String get chatRoomEndPoll => '结束投票';

  @override
  String get chatRoomEndPollFailed => '结束投票失败';

  @override
  String get chatRoomCreatePollTitle => '发起投票';

  @override
  String get chatRoomPollQuestion => '问题';

  @override
  String chatRoomPollOption(int number) {
    return '选项 $number';
  }

  @override
  String get chatRoomPollRemoveOption => '移除选项';

  @override
  String get chatRoomPollAddOption => '添加选项';

  @override
  String get chatRoomPollHideResults => '投票结束后显示结果';

  @override
  String get chatRoomPollHideResultsDescription => '投票进行期间不显示票数';

  @override
  String get chatRoomPollCreate => '发起';

  @override
  String get chatRoomCreatePollFailed => '发起投票失败';

  @override
  String get chatRoomMicrophonePermissionRequired => '需要麦克风权限才能录音。';

  @override
  String get chatRoomStartRecordingFailed => '无法开始录音';

  @override
  String get chatRoomRecordingTooShort => '录音时间太短。';

  @override
  String get chatRoomContinueRecordingFailed => '无法接续录音';

  @override
  String get chatRoomSendRecordingFailed => '录音发送失败';

  @override
  String get chatRoomSendMessageFailed => '消息发送失败';

  @override
  String get chatRoomEditMessageFailed => '消息编辑失败';

  @override
  String chatRoomReplyTargetAnnouncement(String sender, String preview) {
    return '回复 $sender：$preview';
  }

  @override
  String chatRoomMessagesCopied(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '已复制消息',
    );
    return '$_temp0';
  }

  @override
  String chatRoomMessagesDeleted(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '已删除 $count 条消息',
    );
    return '$_temp0';
  }

  @override
  String chatRoomMessagesDeleteFailed(int total, int failures) {
    String _temp0 = intl.Intl.pluralLogic(
      total,
      locale: localeName,
      other: '$total 条消息中有 $failures 条删除失败',
    );
    return '$_temp0';
  }

  @override
  String get chatRoomSendStickerFailed => '贴纸发送失败';

  @override
  String get chatRoomSendImageFailed => '图片发送失败';

  @override
  String get chatRoomSelectFileFailed => '无法选择文件';

  @override
  String get chatRoomSavedToGallery => '已保存到相册';

  @override
  String get chatRoomSaveImageFailed => '无法保存图片';

  @override
  String chatRoomSavedToPath(String path) {
    return '已保存到 $path';
  }

  @override
  String get chatRoomMarkAsReadFailed => '无法将聊天标记为已读';

  @override
  String get chatRoomUndecryptableTitle => '部分消息无法解密';

  @override
  String get chatRoomKeyBackupUnavailable => '此设备无法使用密钥备份。请用其他会话验证此设备，或输入恢复密钥。';

  @override
  String get chatRoomKeysNotInBackup => '部分消息的密钥不在密钥备份中。';

  @override
  String get chatRoomKeyDownloadFailed => '无法从密钥备份下载密钥';

  @override
  String get chatRoomDismiss => '关闭';

  @override
  String chatRoomSenderPreview(String sender, String preview) {
    return '$sender：$preview';
  }

  @override
  String get chatHeaderRoomDetails => '房间详情';

  @override
  String get chatHeaderViewProfile => '查看对方资料';

  @override
  String get chatHeaderLeavingRoom => '正在退出房间…';

  @override
  String get chatHeaderLeaveRoom => '退出房间';

  @override
  String get chatHeaderCloseThread => '关闭讨论串';

  @override
  String get chatHeaderThreadTitle => '讨论串';

  @override
  String get messageListNewMessages => '新消息';

  @override
  String get messageListToday => '今天';

  @override
  String messageListTypingOne(String name) {
    return '$name 正在输入';
  }

  @override
  String messageListTypingTwo(String first, String second) {
    return '$first 和 $second 正在输入';
  }

  @override
  String messageListTypingMany(int count, String first, String second) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$first、$second 和另外 $count 人正在输入',
    );
    return '$_temp0';
  }

  @override
  String get messageListBeginningOfRoom => '已到达房间开头';

  @override
  String get messageListBeginningOfThread => '已到达讨论串开头';

  @override
  String get messageListLoadEarlierFailed => '加载更早的消息失败';

  @override
  String get messageSearchTitle => '搜索消息';

  @override
  String get messageSearchFailed => '消息搜索失败';

  @override
  String get messageSearchClear => '清除搜索';

  @override
  String get messageSearchRange => '搜索范围';

  @override
  String messageSearchLookBack(String range) {
    return '搜索范围：最近 $range';
  }

  @override
  String messageSearchMessageCount(String count) {
    return '$count 条消息';
  }

  @override
  String get messageSearchNoResults => '未找到消息';

  @override
  String get messageSearchServerNoResultsHint => '服务器未找到消息。部分服务器无法搜索中文、日文或韩文。';

  @override
  String get messageSearchOnDevice => '改为在本设备上搜索';

  @override
  String get messageSearchIndexScope => '只搜索本设备已解密的消息';

  @override
  String messageSearchIndexBackfilling(String date) {
    return '已索引到 $date，正在补全';
  }

  @override
  String messageSearchIndexedBackTo(String date) {
    return '已索引到 $date';
  }

  @override
  String get messageSearchOlderHistory => '搜索更早的历史';

  @override
  String get globalSearchTitle => '搜索所有消息';

  @override
  String get globalSearchHint => '输入关键词，搜索所有房间的消息';

  @override
  String get globalSearchIndexScope => '加密房间：只搜索本设备已解密的消息';

  @override
  String get globalSearchEncryptedSkipped => '未搜索加密房间：其索引无法查找这个关键词';

  @override
  String get globalSearchStoredScope => '其他房间：只搜索本设备已加载的消息';

  @override
  String get messageSearchContinue => '继续搜索';

  @override
  String get messageSearchNothingYet => '暂时没有找到消息。服务器上还有更早的消息没有搜索。';

  @override
  String get messageSearchFilterSender => '发送者';

  @override
  String get messageSearchFilterDate => '日期';

  @override
  String get messageSearchFilterType => '类型';

  @override
  String get messageSearchFilterRemove => '移除筛选';

  @override
  String get messageSearchClearFilters => '清除筛选';

  @override
  String messageSearchFilterSummary(String first, int more) {
    return '$first +$more';
  }

  @override
  String get messageSearchKindText => '文本';

  @override
  String get messageSearchKindImage => '图片';

  @override
  String get messageSearchKindVideo => '视频';

  @override
  String get messageSearchKindFile => '文件';

  @override
  String get messageSearchKindVoice => '语音';

  @override
  String get messageSearchSenderPickerTitle => '按发送者筛选';

  @override
  String get messageSearchSenderPickerSearch => '搜索成员';

  @override
  String get messageSearchSenderPickerEmpty => '没有找到成员';

  @override
  String get messageSearchSenderPickerFailed => '无法加载成员';

  @override
  String get messageSearchSenderPickerApply => '应用';

  @override
  String get messageSearchSenderPickerSearchPeople => '按名称或用户 ID 搜索';

  @override
  String get messageSearchSenderPickerNoPeople => '没有找到用户';

  @override
  String get messageSearchOnlyThisSender => '只看此人的消息';

  @override
  String get messageSearchHint => '输入关键词，或按发送者、日期、类型筛选';

  @override
  String get messageSearchResultUnavailable => '这条消息已不可用';

  @override
  String messageSearchVideoWithDuration(String duration) {
    return '视频 · $duration';
  }

  @override
  String messageSearchVideoWithName(String fileName) {
    return '视频：$fileName';
  }

  @override
  String get selectionExit => '退出选择';

  @override
  String selectionCount(int count) {
    return '已选择 $count 条';
  }

  @override
  String get selectionCopyText => '复制文字';

  @override
  String get selectionForward => '转发';

  @override
  String get selectionCannotForward => '部分所选消息无法转发';

  @override
  String get selectionCannotDelete => '你无法删除部分所选消息';

  @override
  String get pinnedMessagesTitle => '置顶消息';

  @override
  String pinnedMessagesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 条置顶消息',
    );
    return '$_temp0';
  }

  @override
  String get pinnedMessagesEmptyTitle => '没有置顶消息';

  @override
  String get pinnedMessagesEmptyDetail => '在重要消息的菜单中将其置顶，房间内的所有人都能在这里找到它们。';

  @override
  String get pinnedMessageFallbackTitle => '置顶消息';

  @override
  String pinnedMessageDateTime(String date, String time) {
    return '$date $time';
  }

  @override
  String get pinnedUnpin => '取消置顶';

  @override
  String pinnedBannerTitle(int position, int total) {
    return '置顶消息 $position/$total';
  }

  @override
  String get pinnedViewAll => '查看全部';

  @override
  String get pinnedMessageDeleted => '消息已删除';

  @override
  String get pinnedMessageLoading => '正在加载消息…';

  @override
  String get pinnedMessageUnavailable => '消息不可用';

  @override
  String threadReplyCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 条回复',
    );
    return '$_temp0';
  }

  @override
  String threadOpenSemantics(String replies) {
    return '打开讨论串，$replies';
  }

  @override
  String get threadListTitle => '讨论串';

  @override
  String get threadListRefresh => '刷新';

  @override
  String get threadListLoadFailed => '无法加载讨论串';

  @override
  String get threadListEmptyTitle => '还没有讨论串';

  @override
  String get threadListEmptyDetail => '在任意消息的菜单中选择“在讨论串中回复”即可发起讨论串。';

  @override
  String get verificationFailedTitle => '验证失败';

  @override
  String get verificationCancelledTitle => '验证已取消';

  @override
  String get verificationCancelledByYou => '你取消了验证。';

  @override
  String verificationCancelledByOther(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备',
      'other': '$userId ',
    });
    return '$_temp0取消了验证。';
  }

  @override
  String get verificationEmojiMismatchByYou => '你报告了表情不一致，该设备未通过验证。';

  @override
  String verificationEmojiMismatchByOther(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备',
      'other': '$userId ',
    });
    return '$_temp0报告了表情不一致，该设备未通过验证。';
  }

  @override
  String get verificationTimedOut => '验证已超时。';

  @override
  String get verificationAnsweredElsewhere => '该请求已在另一台设备上处理。';

  @override
  String get verificationKeyMismatch => '密钥不一致，可能有人在干扰验证。';

  @override
  String get verificationUserMismatch => '已验证的用户与预期用户不一致。';

  @override
  String verificationUnsupportedMethodOffered(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备',
      'other': '$userId ',
    });
    return '$_temp0提供了本应用不支持的验证方式。';
  }

  @override
  String verificationEmojiUnsupported(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你另一台设备上的应用',
      'other': '$userId 的应用',
    });
    return '$_temp0不支持表情验证。';
  }

  @override
  String verificationUnexpectedMessageReceived(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备',
      'other': ' $userId ',
    });
    return '本应用收到了来自$_temp0的意外消息。（$reason）';
  }

  @override
  String verificationOtherAppUnexpectedMessage(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你另一台设备上的应用',
      'other': '$userId 的应用',
    });
    return '$_temp0收到了意外消息。（$reason）';
  }

  @override
  String verificationCancelledWithReason(
    String party,
    String userId,
    String reason,
  ) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备',
      'other': '$userId ',
    });
    return '$_temp0已取消：$reason';
  }

  @override
  String get accentColorRed => '红色';

  @override
  String get accentColorRose => '玫瑰红';

  @override
  String get accentColorPink => '粉色';

  @override
  String get accentColorPurple => '紫色';

  @override
  String get accentColorViolet => '紫罗兰';

  @override
  String get accentColorIndigo => '靛蓝';

  @override
  String get accentColorBlue => '蓝色';

  @override
  String get accentColorSky => '天蓝';

  @override
  String get accentColorCyan => '青色';

  @override
  String get accentColorTeal => '蓝绿';

  @override
  String get accentColorGreen => '绿色';

  @override
  String get accentColorLime => '青柠绿';

  @override
  String get accentColorAmber => '琥珀色';

  @override
  String get accentColorOrange => '橙色';

  @override
  String get accentColorDeepOrange => '深橙色';

  @override
  String get accentColorSlate => '石板灰';

  @override
  String accentColorSemanticLabel(String color) {
    return '$color强调色';
  }

  @override
  String get settingsPushProviderDisabled => '停用';

  @override
  String get settingsTitle => '设置';

  @override
  String get settingsAccountGroup => '账号';

  @override
  String get settingsProfile => '个人资料';

  @override
  String get settingsChangesNotSaved => '更改尚未保存';

  @override
  String get settingsAccount => '账号';

  @override
  String get settingsManageAccount => '管理账号';

  @override
  String get settingsDevices => '设备';

  @override
  String get settingsEncryption => '加密';

  @override
  String get settingsIgnoredUsers => '已屏蔽的用户';

  @override
  String get settingsAppGroup => '应用';

  @override
  String get settingsExperimentalGroup => '实验性功能';

  @override
  String get settingsCalls => '语音和视频通话';

  @override
  String get settingsCallsDescription => '实验性功能，可能无法稳定使用。关闭时来电不会响铃，也不显示通话按钮';

  @override
  String get settingsGeneral => '通用';

  @override
  String get settingsNotifications => '通知';

  @override
  String get settingsAbout => '关于';

  @override
  String get aboutVersion => '版本';

  @override
  String get aboutLicenses => '开源许可';

  @override
  String get aboutPrivacyPolicy => '隐私政策';

  @override
  String get licensesSounds => '声音';

  @override
  String get licensesDartPackages => 'Flutter 和 Dart 包';

  @override
  String get licensesRustCrates => 'Rust crate';

  @override
  String licensesCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 份许可',
    );
    return '$_temp0';
  }

  @override
  String get settingsLogout => '退出登录';

  @override
  String get settingsLogoutConfirmation => '确定要退出登录吗？本地聊天记录将被清除。';

  @override
  String get settingsLogoutFailed => '退出登录失败';

  @override
  String get accountsTitle => '账号';

  @override
  String get accountsSwitch => '切换账号';

  @override
  String get accountsSwitchOthersUnread => '切换账号，其他账号有未读消息';

  @override
  String get accountsOtherAccounts => '其他账号';

  @override
  String get accountsSignedIn => '已登录的账号';

  @override
  String get accountsAddAccount => '添加账号';

  @override
  String get accountsAddAccountSubtitle => '登录另一个 Matrix 账号';

  @override
  String get accountsManage => '账号设置';

  @override
  String get accountsSwitching => '正在切换账号';

  @override
  String get startupFailed => 'Meteor 无法启动';

  @override
  String get accountsSwitchFailed => '无法切换账号';

  @override
  String get accountsNeedsSignIn => '需要重新登录';

  @override
  String get accountsSignInAgain => '重新登录';

  @override
  String loginWrongAccount(String userId) {
    return '这不是要重新登录的账号。请用 $userId 登录。';
  }

  @override
  String accountsSignInAgainSubtitle(String userId) {
    return '重新登录 $userId';
  }

  @override
  String get accountsRemove => '移除账号';

  @override
  String accountsRemoveConfirmation(String userId) {
    return '要从此设备移除 $userId 吗？它在此设备上的本地聊天记录和加密密钥都会被删除。只有密钥在密钥备份中的加密消息才能继续阅读。';
  }

  @override
  String get accountsRemoveFailed => '无法移除账号';

  @override
  String settingsLogoutConfirmationSwitch(String userId, String nextUserId) {
    return '确定要退出 $userId 吗？它的本地聊天记录将被清除，Meteor 会切换到 $nextUserId。';
  }

  @override
  String get settingsEnableNotifications => '启用通知';

  @override
  String get settingsEnableNotificationsDescription => '收到新消息时显示系统通知';

  @override
  String get settingsWhenToNotify => '通知时机';

  @override
  String get settingsNotifyInForeground => '使用应用时也通知';

  @override
  String get settingsNotifyInForegroundDescription => '对当前未查看的房间也发送通知';

  @override
  String get settingsMentionsOnly => '此设备仅通知提及';

  @override
  String get settingsMentionsOnlyDescription => '无论上面的规则如何，此设备只在消息提及你时通知';

  @override
  String get settingsChatSounds => '聊天音效';

  @override
  String get settingsChatSoundsDescription => '在打开的聊天中，自己的消息送达或收到别人的消息时播放提示音';

  @override
  String get settingsFullScreenCalls => '全屏显示来电';

  @override
  String get settingsFullScreenCallsDescription =>
      'Android 目前只用通知显示来电。允许 Meteor 使用全屏通知后，来电会显示在锁屏上。';

  @override
  String get settingsPushProviderDisabledDescription => '仅在 Meteor 运行时通知';

  @override
  String get settingsPushProviderFcmDescription =>
      'Meteor 关闭时通过 Google/Apple 推送服务送达通知';

  @override
  String get settingsPushService => '推送服务';

  @override
  String get settingsPushUnavailable => '此版本的 Meteor 暂不支持推送。';

  @override
  String get settingsPushProviderUnifiedPushDescription =>
      'Meteor 关闭时通过 UnifiedPush 分发器应用送达通知';

  @override
  String get settingsPushProviderUnifiedPushLinuxDescription =>
      'Meteor 关闭时由 UnifiedPush 分发器送达通知，运行时由 Meteor 自己接收';

  @override
  String get settingsUnifiedPushNoDistributor =>
      '先安装一个 UnifiedPush 分发器（比如 ntfy），才能用这种方式接收通知。';

  @override
  String get settingsUnifiedPushLookAgain => '重新查找';

  @override
  String get settingsUnifiedPushChoose => '选择送达通知的应用。';

  @override
  String get settingsUnifiedPushDistributor => '分发器';

  @override
  String settingsUnifiedPushRegistering(String distributor) {
    return '正在等待 $distributor…';
  }

  @override
  String settingsUnifiedPushRegistered(String distributor) {
    return '通知经由 $distributor 送达。';
  }

  @override
  String settingsUnifiedPushFailed(String distributor) {
    return '$distributor 无法为 Meteor 设置通知。';
  }

  @override
  String settingsUnifiedPushFailedNetwork(String distributor) {
    return '$distributor 连不上它的服务器。';
  }

  @override
  String settingsUnifiedPushFailedActionRequired(String distributor) {
    return '打开 $distributor 完成设置。';
  }

  @override
  String get settingsUnifiedPushUnavailable => 'Meteor 现在无法连接此设备上的分发器。';

  @override
  String get settingsUnifiedPushEnded => '分发器结束了 Meteor 的注册。选择一个分发器即可重新接收通知。';

  @override
  String settingsUnifiedPushFailedUnreachable(String distributor) {
    return '$distributor 没有运行，它启动后 Meteor 会立即注册。';
  }

  @override
  String get settingsUnifiedPushFailedNameTaken =>
      '另一个程序占用了 Meteor 在会话总线上的名称，分发器无法联系 Meteor。';

  @override
  String get settingsTheme => '主题';

  @override
  String get settingsThemeSystem => '跟随系统';

  @override
  String get settingsThemeLight => '浅色';

  @override
  String get settingsThemeDark => '深色';

  @override
  String get settingsPureBackground => '纯色背景';

  @override
  String get settingsPureBackgroundDescription => '使用纯白或纯黑背景，而非带色调的背景';

  @override
  String get settingsAccentColor => '强调色';

  @override
  String get settingsFollowSystemAccentColor => '跟随系统配色';

  @override
  String get settingsFollowSystemAccentColorDescription => '使用壁纸或系统设置中的强调色';

  @override
  String get settingsChat => '聊天';

  @override
  String get settingsTreatMessagesAsMarkdown => '将消息视为 Markdown';

  @override
  String get settingsTreatMessagesAsMarkdownDescription =>
      '发送时格式化 **粗体**、_斜体_、`代码` 等';

  @override
  String get settingsShowDeletedMessages => '显示已删除的消息';

  @override
  String get settingsShowDeletedMessagesDescription => '在聊天中被删除的消息处留下提示';

  @override
  String get settingsAnimateMessageDeletion => '删除消息动画';

  @override
  String get settingsAnimateMessageDeletionDescription =>
      '被删除的消息碎成粒子飘散，而不是立即消失';

  @override
  String get settingsUseServerMessageSearch => '在服务器上搜索消息';

  @override
  String get settingsUseServerMessageSearchDescription =>
      '在服务器上搜索未加密房间的全部历史记录。部分服务器无法搜索中文、日文或韩文；关闭后改为搜索本设备已加载的历史记录';

  @override
  String get settingsAutoplayAnimations => '自动播放动图';

  @override
  String get settingsAutoplayAnimationsDescription => 'GIF、动画图片和短视频在时间线里静音循环播放';

  @override
  String get messageAnimationPlay => '播放动图';

  @override
  String get settingsHideUnknownEvents => '隐藏未知事件';

  @override
  String get settingsHideUnknownEventsDescription =>
      '不显示 Meteor 不认识的消息类型，而不是显示其文字';

  @override
  String get settingsVoiceMessages => '语音消息';

  @override
  String get settingsPlayVoiceMessagesInSequence => '连续播放语音消息';

  @override
  String get settingsPlayVoiceMessagesInSequenceDescription =>
      '一条播完后，自动播放同一聊天中下一条未听过的语音';

  @override
  String get settingsKeepVoicePlaying => '离开聊天后继续播放';

  @override
  String get settingsKeepVoicePlayingDescription => '在顶部显示播放条，可暂停、关闭或回到原消息';

  @override
  String get settingsVoicePlaybackSpeed => '播放速度';

  @override
  String get settingsVoicePlaybackSpeedDescription => '适用于语音和音频消息';

  @override
  String get voicePlayerPlay => '播放';

  @override
  String get voicePlayerPause => '暂停';

  @override
  String get voicePlayerClose => '关闭播放器';

  @override
  String get voicePlayerSpeed => '切换播放速度';

  @override
  String get voicePlayerShowMessage => '查看消息';

  @override
  String get settingsPrivacy => '隐私';

  @override
  String get settingsShareOnlineStatus => '分享在线状态';

  @override
  String get settingsShareOnlineStatusDescription => '让他人看到你在线或离开。关闭后，你将显示为离线';

  @override
  String get settingsSendReadReceipts => '发送已读回执';

  @override
  String get settingsSendReadReceiptsDescription =>
      '让他人看到你读到了哪条消息。关闭后，只有你自己的设备会同步阅读进度';

  @override
  String get settingsSendTypingNotifications => '发送“正在输入”提示';

  @override
  String get settingsSendTypingNotificationsDescription => '让他人看到你正在输入消息';

  @override
  String get settingsLinkPreviewsInUnencryptedRooms => '未加密房间的链接预览';

  @override
  String get settingsLinkPreviewsInUnencryptedRoomsDescription =>
      '由你的主服务器读取链接的网页，在消息下显示卡片';

  @override
  String get settingsLinkPreviewsInEncryptedRooms => '加密房间的链接预览';

  @override
  String get settingsLinkPreviewsInEncryptedRoomsDescription =>
      '你的主服务器会得知加密房间里别人发给你的链接';

  @override
  String linkPreviewOpen(String title) {
    return '打开链接：$title';
  }

  @override
  String get settingsShowMoreErrorMessages => '显示更多错误信息';

  @override
  String get settingsShowMoreErrorMessagesDescription => '同时提示后台操作失败，并附带技术细节';

  @override
  String get settingsWindow => '窗口';

  @override
  String get settingsUseSystemTitleBar => '使用系统标题栏';

  @override
  String get settingsRestartToApply => '重启 Meteor 以应用此更改';

  @override
  String get settingsUseSystemTitleBarDescription =>
      '由桌面环境绘制标题栏，而不使用应用配色。重启后生效';

  @override
  String get settingsChatFontSize => '聊天字体大小';

  @override
  String get settingsChatFontSizeDescription => '在系统文字大小的基础上缩放聊天字体';

  @override
  String get settingsFontPreviewTitle => '消息预览';

  @override
  String get settingsFontPreviewText => '敏捷的棕色狐狸跳过了那只懒狗。';

  @override
  String get settingsFontSizeSmall => '小';

  @override
  String get settingsFontSizeDefault => '默认';

  @override
  String get settingsFontSizeLarge => '大';

  @override
  String get settingsFontSizeReset => '重置';

  @override
  String get settingsIdCopied => 'ID 已复制到剪贴板';

  @override
  String get settingsLoading => '加载中…';

  @override
  String get settingsUnavailable => '不可用';

  @override
  String get settingsAccountUnavailable => '账号不可用';

  @override
  String get settingsCopyId => '复制 ID';

  @override
  String get sasCompareEmojis => '比对表情';

  @override
  String get sasTheyDontMatch => '不一致';

  @override
  String get sasTheyMatch => '一致';

  @override
  String get sasAcceptOnOtherDevice => '请在你的另一台设备上接受验证请求。';

  @override
  String sasDevice(String deviceId) {
    return '设备：$deviceId';
  }

  @override
  String sasUser(String userId) {
    return '用户：$userId';
  }

  @override
  String get sasWaitingForOtherDevice => '正在等待另一台设备确认。';

  @override
  String get verificationWaitingToStart => '正在等待对方开始表情比对。';

  @override
  String get verificationStartSas => '用表情比对';

  @override
  String get verificationQrTitle => '扫描二维码';

  @override
  String verificationQrScanPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '用你的另一台设备扫描这个二维码。',
      'other': '请 $userId 扫描这个二维码。',
    });
    return '$_temp0';
  }

  @override
  String get verificationScanTheirCode => '扫描对方的二维码';

  @override
  String get verificationScanBack => '返回';

  @override
  String verificationChooseMethod(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '扫描你另一台设备显示的二维码，或者比对表情。',
      'other': '扫描 $userId 显示的二维码，或者比对表情。',
    });
    return '$_temp0';
  }

  @override
  String verificationScanOnly(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '扫描你另一台设备显示的二维码。',
      'other': '扫描 $userId 显示的二维码。',
    });
    return '$_temp0';
  }

  @override
  String verificationScanPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '把摄像头对准你另一台设备显示的二维码。',
      'other': '把摄像头对准 $userId 显示的二维码。',
    });
    return '$_temp0';
  }

  @override
  String get verificationScanNotACode => '这不是验证用的二维码。请扫描对方设备显示的二维码。';

  @override
  String get verificationScanOtherVerification => '这个二维码属于另一次验证。请扫描现在显示的二维码。';

  @override
  String get verificationQrCodeLabel => '验证二维码';

  @override
  String get verificationUseEmojiInstead => '改用表情比对';

  @override
  String get verificationQrScannedTitle => '确认扫描结果';

  @override
  String verificationQrScannedPrompt(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备已扫描二维码。它是否显示验证成功？',
      'other': '$userId 已扫描二维码。对方设备是否显示验证成功？',
    });
    return '$_temp0';
  }

  @override
  String get verificationQrScanConfirm => '是';

  @override
  String get verificationQrScanDeny => '否';

  @override
  String verificationScanNotConfirmed(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你确认另一台设备没有显示验证成功，',
      'other': '你确认 $userId 的设备没有显示验证成功，',
    });
    return '$_temp0验证已取消。';
  }

  @override
  String get verificationDoneTitle => '验证完成';

  @override
  String verificationDone(String party, String userId) {
    String _temp0 = intl.Intl.selectLogic(party, {
      'self': '你的另一台设备已验证。',
      'other': '已验证 $userId。',
    });
    return '$_temp0';
  }

  @override
  String get verificationWaitingTitle => '等待验证';

  @override
  String verificationRequestsTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '验证请求',
    );
    return '$_temp0';
  }

  @override
  String verificationWaitingForUser(String userId) {
    return '正在等待 $userId 接受表情验证请求。';
  }

  @override
  String verificationIncomingRequest(String userId, String deviceId) {
    return '$userId 想通过设备 $deviceId 进行验证。';
  }

  @override
  String get verificationDecline => '拒绝';

  @override
  String get verificationAccept => '接受';

  @override
  String get devicesTitle => '设备';

  @override
  String get devicesSort => '排序';

  @override
  String get devicesSortByName => '按名称排序';

  @override
  String get devicesSortByLastActive => '按最近活跃排序';

  @override
  String get devicesRefresh => '刷新';

  @override
  String get devicesThisDevice => '当前设备';

  @override
  String get devicesNoOtherDevices => '没有其他设备';

  @override
  String get devicesOtherDevices => '其他设备';

  @override
  String get devicesRenameTitle => '重命名设备';

  @override
  String get devicesNameLabel => '设备名称';

  @override
  String get devicesRenamed => '设备已重命名';

  @override
  String get devicesRenameFailed => '无法重命名设备';

  @override
  String get devicesLoadFailed => '无法加载设备列表';

  @override
  String get devicesLogOutFailed => '无法登出设备';

  @override
  String get devicesStartVerificationFailed => '无法开始验证';

  @override
  String get devicesLogOutDeviceTitle => '让设备退出登录';

  @override
  String devicesLogOutDeviceMessage(String device) {
    return '要让“$device”退出登录吗？该设备需要重新登录，且将无法访问尚未备份的加密消息。';
  }

  @override
  String get devicesLoggedOut => '设备已退出登录';

  @override
  String get devicesConfirmPasswordTitle => '确认你的密码';

  @override
  String get devicesPasswordLabel => '密码';

  @override
  String get devicesContinue => '继续';

  @override
  String get devicesManageOnlineTitle => '在线管理设备';

  @override
  String get devicesManageOnlineNoLinkMessage =>
      '你的主服务器要求在其账号管理页面让设备退出登录，但未提供链接。';

  @override
  String get devicesManageOnlineMessage => '你的主服务器要求在其账号管理页面让设备退出登录。';

  @override
  String get devicesOpen => '打开';

  @override
  String get devicesOpenAccountManagementFailed => '无法打开账号管理页面';

  @override
  String get devicesLogOut => '退出登录';

  @override
  String get devicesLogOutCurrentMessage => '要在此设备上退出登录吗？本地聊天记录将被清除。';

  @override
  String get devicesActiveNow => '当前活跃';

  @override
  String devicesSeenFromIp(String ip) {
    return 'IP $ip';
  }

  @override
  String devicesActivityFromIp(String activity, String ip) {
    return '$activity · IP $ip';
  }

  @override
  String get devicesVerify => '验证';

  @override
  String get devicesOptions => '设备选项';

  @override
  String get devicesRename => '重命名';

  @override
  String get devicesNoEncryption => '未加密';

  @override
  String get devicesVerified => '已验证';

  @override
  String get devicesUnverified => '未验证';

  @override
  String get devicesActiveJustNow => '刚刚活跃';

  @override
  String devicesActiveMinutesAgo(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other: '$minutes 分钟前活跃',
    );
    return '$_temp0';
  }

  @override
  String devicesActiveHoursAgo(int hours) {
    String _temp0 = intl.Intl.pluralLogic(
      hours,
      locale: localeName,
      other: '$hours 小时前活跃',
    );
    return '$_temp0';
  }

  @override
  String get devicesActiveYesterday => '昨天活跃';

  @override
  String devicesActiveDaysAgo(int days) {
    String _temp0 = intl.Intl.pluralLogic(
      days,
      locale: localeName,
      other: '$days 天前活跃',
    );
    return '$_temp0';
  }

  @override
  String devicesActiveOnDate(DateTime date) {
    final intl.DateFormat dateDateFormat = intl.DateFormat.yMMMd(localeName);
    final String dateString = dateDateFormat.format(date);

    return '$dateString活跃';
  }

  @override
  String get accountTitle => '账号';

  @override
  String get accountPasswordChanged => '密码已修改';

  @override
  String get accountChangePassword => '修改密码';

  @override
  String get accountChangePasswordDescription => '修改密码后，你的主服务器可能会让你的其他设备退出登录。';

  @override
  String get accountCurrentPassword => '当前密码';

  @override
  String get accountEnterCurrentPassword => '请输入当前密码';

  @override
  String get accountNewPassword => '新密码';

  @override
  String get accountEnterNewPassword => '请输入新密码';

  @override
  String get accountPasswordMustDiffer => '新密码不能与当前密码相同';

  @override
  String get accountConfirmNewPassword => '确认新密码';

  @override
  String get accountPasswordsDoNotMatch => '两次输入的密码不一致';

  @override
  String get accountPasswordTooWeak => '新密码强度不够';

  @override
  String get accountChangePasswordFailed => '无法修改密码';

  @override
  String get accountDeactivateFailed => '无法停用账号';

  @override
  String get accountChangingPassword => '正在修改…';

  @override
  String get accountDeactivate => '停用账号';

  @override
  String get accountDeactivateDescription =>
      '永久停用你的账号。你将在所有设备上退出登录并退出所有房间，任何人都无法再登录此账号。此操作无法撤销。';

  @override
  String get accountDeactivateDialogTitle => '停用账号？';

  @override
  String get accountDeactivateDialogMessage =>
      '此操作将永久停用你的账号。账号无法重新启用，你的用户 ID 也无法再被注册。';

  @override
  String accountDeactivateTypeToConfirm(String matrixId) {
    return '请输入 $matrixId 以确认。';
  }

  @override
  String get accountMatrixIdLabel => 'Matrix ID';

  @override
  String get accountPasswordLabel => '密码';

  @override
  String get accountDeactivateConfirm => '停用';

  @override
  String get profileTitle => '个人资料';

  @override
  String get profileDisplayName => '昵称';

  @override
  String get profileDisplayNameHint => '其他人看到的你的名字';

  @override
  String get profileTipTitle => '让大家认出你';

  @override
  String get profileTipBody => '你的个人资料会同步到 Matrix，好友和房间都能显示你最新的头像和昵称。';

  @override
  String get profileSaving => '正在保存…';

  @override
  String get profileSaveChanges => '保存更改';

  @override
  String get profileImageTooLarge => '请选择小于 10 MB 的图片';

  @override
  String get profileImageUnreadable => '无法读取所选图片';

  @override
  String get profileImageUnsupported => '请选择 JPG、PNG、GIF 或 WebP 格式的图片';

  @override
  String get profileImagePickerFailed => '无法打开图片选择器';

  @override
  String get profileUpdateFailed => '无法更新个人资料';

  @override
  String get profileLoading => '加载中…';

  @override
  String get profileUnknownUser => '未知用户';

  @override
  String get profileMatrixProfile => 'Matrix 个人资料';

  @override
  String get profileChangeAvatarSemanticLabel => '更换个人头像';

  @override
  String get encryptionTitle => '加密';

  @override
  String get encryptionRefresh => '刷新';

  @override
  String get encryptionEnterRecoveryKey => '请输入恢复密钥';

  @override
  String get encryptionRecoveryKeyAccepted => '已接受恢复密钥';

  @override
  String get encryptionRecoveryKeyRejected => '恢复密钥未被接受';

  @override
  String get encryptionRecoveryFailed => '无法使用恢复密钥恢复';

  @override
  String get encryptionStatusFailed => '无法加载加密状态';

  @override
  String get encryptionEnableBackupFailed => '无法启用备份';

  @override
  String get encryptionResetBackupFailed => '无法重置备份';

  @override
  String get encryptionEnableBackup => '启用密钥备份';

  @override
  String get encryptionEnableBackupMessage => '为此账号创建恢复密钥。';

  @override
  String get encryptionEnablingBackup => '正在生成加密备份…';

  @override
  String get encryptionSaveRecoveryKey => '请立即保存此恢复密钥，它不会再次显示。';

  @override
  String get encryptionResetBackup => '重置密钥备份';

  @override
  String get encryptionResetBackupMessage => '替换当前备份并创建新的恢复密钥。';

  @override
  String get encryptionResettingBackup => '正在重置加密备份…';

  @override
  String get encryptionSaveNewRecoveryKey => '请立即保存此新的恢复密钥，它不会再次显示。';

  @override
  String get encryptionCopyKey => '复制密钥';

  @override
  String get encryptionRecoveryKeySaved => '我已保存';

  @override
  String get encryptionShowRecoveryKey => '显示恢复密钥';

  @override
  String get encryptionHideRecoveryKey => '隐藏恢复密钥';

  @override
  String get encryptionBackup => '密钥备份';

  @override
  String get encryptionBackupEnabledDescription => '此账号已启用密钥备份。';

  @override
  String get encryptionBackupDisabledDescription => '为新设备创建恢复密钥。';

  @override
  String get encryptionBackupEnabled => '密钥备份已启用';

  @override
  String get encryptionBackupMissingKey => '此设备还没有备份密钥';

  @override
  String get encryptionBackupMissingKeyDescription =>
      '你的账号已有密钥备份。在线的已验证设备会自动共享密钥，你也可以在下方输入恢复密钥。';

  @override
  String get encryptionBackupMissingKeyUnverifiedDescription =>
      '你的账号已有密钥备份。请用其他设备验证此设备，或在下方输入恢复密钥。';

  @override
  String get encryptionBackupStateUnknown => '无法检查密钥备份。请刷新重试。';

  @override
  String get encryptionRestoreBackup => '恢复';

  @override
  String get encryptionRestoreBackupWithRecoveryKey => '使用恢复密钥恢复';

  @override
  String get encryptionRestoreBackupWithRecoveryKeyDescription =>
      '输入备份的恢复密钥。如果已经丢失，可以在“危险操作”中重新开始。';

  @override
  String get encryptionRestoreSecretsWithRecoveryKeyDescription =>
      '此设备缺少账号的部分加密密钥。请输入恢复密钥来补全。';

  @override
  String get encryptionDeviceVerified => '此设备已验证';

  @override
  String get encryptionDeviceUnverified => '此设备未验证';

  @override
  String encryptionRecoveryState(String state) {
    String _temp0 = intl.Intl.selectLogic(state, {
      'enabled': '已启用',
      'disabled': '未启用',
      'incomplete': '未完成',
      'other': '未知',
    });
    return '恢复：$_temp0';
  }

  @override
  String get encryptionVerifyWithRecoveryKey => '使用恢复密钥验证';

  @override
  String get encryptionVerifyWithRecoveryKeyDescription => '输入恢复密钥以验证此设备。';

  @override
  String get encryptionRecoveryKey => '恢复密钥';

  @override
  String get encryptionVerify => '验证';

  @override
  String get encryptionVerifyWithAnotherDevice => '使用其他设备验证';

  @override
  String get encryptionVerifyWithAnotherDeviceDescription =>
      '与你的其他设备比对表情以验证此设备，并在“设备”页面管理你的所有设备。';

  @override
  String get encryptionDevices => '设备';

  @override
  String encryptionUnverifiedDevices(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 台设备未验证',
    );
    return '$_temp0';
  }

  @override
  String get encryptionAllDevicesVerified => '其他设备均已验证';

  @override
  String get encryptionDangerZone => '危险操作';

  @override
  String get encryptionResetIdentity => '重置加密身份';

  @override
  String get encryptionResetIdentityDescription =>
      '消息无法解密或恢复密钥丢失时，用新的加密密钥重新开始。';

  @override
  String get encryptionResetIdentityTitle => '重置加密身份？';

  @override
  String get encryptionResetIdentityMessage =>
      '仅在无法再使用其他已验证设备或恢复密钥，或者新消息无法解密时这样做。';

  @override
  String get encryptionResetIdentityConsequenceContacts =>
      '联系人会看到你的身份已改变，需要重新验证你。';

  @override
  String get encryptionResetIdentityConsequenceDevices => '你的其他设备需要重新验证。';

  @override
  String get encryptionResetIdentityConsequenceBackup =>
      '旧的密钥备份会被删除。密钥只存在于备份、本设备上没有的历史消息将无法再解密。';

  @override
  String get encryptionResetIdentityConsequenceLocalKeys => '本设备上已有的密钥会保留。';

  @override
  String get encryptionResetIdentityUnderstand => '我了解后果';

  @override
  String get encryptionResetIdentityConfirm => '重置';

  @override
  String get encryptionResettingIdentity => '正在重置加密身份…';

  @override
  String get encryptionResetIdentityPasswordTitle => '确认密码';

  @override
  String get encryptionResetIdentityPasswordMessage => '输入账号密码以上传新的加密身份。';

  @override
  String get encryptionResetIdentityPasswordLabel => '密码';

  @override
  String get encryptionResetIdentityWrongPassword => '密码不正确，请重新输入。';

  @override
  String get encryptionResetIdentityApprovalTitle => '在浏览器中批准';

  @override
  String get encryptionResetIdentityApprovalMessage =>
      '请在浏览器中打开账号页面并批准重置，批准后这里会自动继续。';

  @override
  String get encryptionResetIdentityApprovalSite => '账号页面所在站点';

  @override
  String get encryptionResetIdentityOpenBrowser => '在浏览器中打开';

  @override
  String get encryptionResetIdentityOpenBrowserFailed => '无法打开浏览器。';

  @override
  String get encryptionResetIdentityApprovalLinkInvalid =>
      '服务器给出的审批链接不是安全的 HTTPS 地址，因此没有打开。';

  @override
  String get encryptionResetIdentityApproved => '我已批准';

  @override
  String get encryptionResetIdentityDoneTitle => '加密身份已重置';

  @override
  String get encryptionResetIdentityDoneMessage =>
      '请设置新的恢复密钥，以便验证新设备和恢复消息。旧的恢复密钥已失效。';

  @override
  String get encryptionResetIdentitySetUpRecovery => '设置恢复密钥';

  @override
  String get encryptionResetIdentityLater => '稍后';

  @override
  String get encryptionResetIdentityFailed => '无法重置加密身份';

  @override
  String get encryptionResetIdentityRetryHint => '可以放心重试：重新开始会修复中途中断的重置。';

  @override
  String get encryptionRecoveryKeyCopiedLabel => '已复制';

  @override
  String get ignoredUsersUnblocked => '已取消屏蔽该用户';

  @override
  String get ignoredUsersUnblockFailed => '无法取消屏蔽该用户';

  @override
  String get ignoredUsersTitle => '已屏蔽的用户';

  @override
  String get ignoredUsersLoadFailed => '无法加载已屏蔽的用户';

  @override
  String get ignoredUsersRefresh => '刷新';

  @override
  String get ignoredUsersEmpty => '没有已屏蔽的用户';

  @override
  String get ignoredUsersEmptyDescription => '你在用户资料页屏蔽的用户会显示在这里。';

  @override
  String get ignoredUsersUnblock => '取消屏蔽';

  @override
  String get roomListNewChat => '新聊天';

  @override
  String roomListNewChatTooltip(String shortcut) {
    return '新聊天（$shortcut）';
  }

  @override
  String get roomListChats => '聊天';

  @override
  String get roomListSpaces => '空间';

  @override
  String get roomListAcceptInviteFailed => '无法接受邀请';

  @override
  String get roomListRejectInviteFailed => '无法拒绝邀请';

  @override
  String get roomListLeaveRoomTitle => '退出房间？';

  @override
  String roomListLeaveRoomMessage(String roomName) {
    return '你将不再收到来自“$roomName”的消息。';
  }

  @override
  String get roomListLeave => '退出';

  @override
  String get roomListLeaveRoomFailed => '无法退出房间';

  @override
  String get roomListPinFailed => '无法更新置顶状态';

  @override
  String get roomListReorderFailed => '无法调整置顶房间的顺序';

  @override
  String get roomListDirectFlagFailed => '无法更新私聊标记';

  @override
  String get roomListDiscover => '探索';

  @override
  String get roomListDiscoverSubtitle => '查找并加入公开房间';

  @override
  String get roomListDirectChat => '私聊';

  @override
  String get roomListDirectChatSubtitle => '发起一对一聊天';

  @override
  String get roomListNewRoom => '新建房间';

  @override
  String get roomListNewRoomSubtitle => '创建新的多人房间';

  @override
  String get roomListSelectRoomTitle => '选择一个房间';

  @override
  String get roomListSelectRoomMessage => '从房间列表中选择一个聊天，即可在此查看。';

  @override
  String get roomListEmptyTitle => '暂无聊天';

  @override
  String get roomListEmptyMessage => '加入一个房间，开始聊天吧';

  @override
  String get roomListNoResults => '未找到房间';

  @override
  String roomListNoResultsForQuery(String query) {
    return '没有与“$query”匹配的房间';
  }

  @override
  String roomListSearchMessages(String query) {
    return '在消息中搜索“$query”';
  }

  @override
  String get roomListNoResultsHint => '换个房间名称试试。';

  @override
  String get roomSearchHint => '搜索房间';

  @override
  String get roomSearchClear => '清除搜索';

  @override
  String get roomTileInvitedYou => '邀请你加入此房间';

  @override
  String get roomTileAcceptInvite => '接受';

  @override
  String get roomTileRejectInvite => '拒绝';

  @override
  String get roomTileDeclineAndBlock => '拒绝并屏蔽';

  @override
  String declineInviteTitle(String roomName) {
    return '要拒绝加入 $roomName 的邀请吗？';
  }

  @override
  String declineInviteBlock(String name) {
    return '屏蔽 $name';
  }

  @override
  String get roomTilePin => '置顶';

  @override
  String get roomTileUnpin => '取消置顶';

  @override
  String get roomTilePinning => '正在置顶…';

  @override
  String get roomTileUnpinning => '正在取消置顶…';

  @override
  String get roomTileMarkDirect => '标记为私聊';

  @override
  String get roomTileUnmarkDirect => '取消私聊标记';

  @override
  String get roomTileMarkingDirect => '正在标记为私聊…';

  @override
  String get roomTileUnmarkingDirect => '正在取消私聊标记…';

  @override
  String get roomTileLeaveRoom => '退出房间';

  @override
  String get roomTileLeavingRoom => '正在退出房间…';

  @override
  String roomTileSenderPrefix(String sender) {
    return '$sender：';
  }

  @override
  String get roomTileSenderYou => '你';

  @override
  String get syncConnectingTitle => '连接中…';

  @override
  String get syncUpdatingTitle => '更新中…';

  @override
  String get syncNotSyncing => '未同步';

  @override
  String get syncShowDetails => '查看同步详情';

  @override
  String syncNextAttemptIn(int seconds) {
    return '$seconds 秒后重试';
  }

  @override
  String get syncRetrying => '正在重试…';

  @override
  String get syncNotSyncingSummary => 'Meteor 无法与此主服务器同步。';

  @override
  String get syncUpdatingDetailsTitle => '更新中';

  @override
  String get syncUpdatingSummary => '正在从你的主服务器获取最新内容。';

  @override
  String get syncConnectingDetailsTitle => '连接中';

  @override
  String get syncConnectingSummary =>
      '在 Meteor 重新连接之前，你的聊天可能不是最新的。Meteor 会自动持续重试。';

  @override
  String get syncCheckAgain => '重新检查';

  @override
  String get syncRetryNow => '立即重试';

  @override
  String spaceMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String spaceRoomCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 个房间',
    );
    return '$_temp0';
  }

  @override
  String get spaceFactSeparator => ' · ';

  @override
  String get spaceRoomFactSpace => '空间';

  @override
  String get spaceRoomFactSuggested => '推荐';

  @override
  String get spaceRoomAcceptInvite => '接受';

  @override
  String get spaceRoomRequested => '已申请';

  @override
  String get spaceRoomBanned => '已被封禁';

  @override
  String get spaceRoomJoin => '加入';

  @override
  String get spaceRoomAskToJoin => '申请加入';

  @override
  String get spaceRoomInviteOnly => '仅限邀请';

  @override
  String get spaceJoinSpace => '加入空间';

  @override
  String get spaceAskToJoinSpace => '申请加入空间';

  @override
  String get spaceDeclineInvite => '拒绝';

  @override
  String get spaceMembers => '成员';

  @override
  String get spaceLeave => '退出空间';

  @override
  String get spaceJoinRulePublic => '公开';

  @override
  String get spaceJoinRuleInvite => '仅限邀请';

  @override
  String get spaceJoinRuleKnock => '需申请加入';

  @override
  String get spaceJoinRuleRestricted => '空间成员';

  @override
  String get spaceJoinRuleKnockRestricted => '空间成员或申请加入';

  @override
  String get spaceJoinRuleUnknown => '未知访问权限';

  @override
  String get spaceKindPublic => '公开空间';

  @override
  String get spaceKindInvite => '仅限邀请的空间';

  @override
  String get spaceKindKnock => '需申请加入的空间';

  @override
  String get spaceKindRestricted => '仅限空间成员的空间';

  @override
  String get spaceKindKnockRestricted => '空间成员或申请加入的空间';

  @override
  String get spaceKindUnknown => '访问权限未知的空间';

  @override
  String spaceLeaveTitle(String spaceName) {
    return '退出“$spaceName”？';
  }

  @override
  String get spaceLeaveLastAdminWarning => '你是此空间唯一的管理员。你退出后，将没有人能管理它。';

  @override
  String get spaceLeaveNoRoomsMessage => '你将不再看到此空间及其中你未加入的房间。';

  @override
  String spaceLeaveWithRooms(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '退出空间和 $count 个房间',
      zero: '退出空间',
    );
    return '$_temp0';
  }

  @override
  String get spaceLeaveAlsoLeaveRooms => '同时退出以下房间：';

  @override
  String get spaceLeavePreviewFailed => '无法加载此空间的房间';

  @override
  String get spaceLeaveFailed => '无法退出空间';

  @override
  String get spaceSelectAll => '全选';

  @override
  String get spaceDeselectAll => '取消全选';

  @override
  String get spaceLastAdmin => '你是唯一的管理员';

  @override
  String spaceAskedToJoin(String roomName) {
    return '已申请加入“$roomName”';
  }

  @override
  String spaceJoinRoomFailed(String roomName) {
    return '无法加入“$roomName”';
  }

  @override
  String spaceLeft(String spaceName) {
    return '已退出“$spaceName”';
  }

  @override
  String get spaceInfo => '空间信息';

  @override
  String get spaceNoRooms => '此空间还没有房间';

  @override
  String get spacesSettingsTooltip => '设置';

  @override
  String get spacesInvites => '邀请';

  @override
  String get spacesYourSpaces => '你的空间';

  @override
  String get spacesInvitedYou => '邀请你加入此空间';

  @override
  String get spacesEmptyTitle => '暂无空间';

  @override
  String get spacesEmptyMessage => '空间可以将房间和成员归类整理。你加入或受邀加入的空间会显示在这里。';

  @override
  String get discoverTitle => '探索';

  @override
  String get discoverServerHint => '例如 matrix.org';

  @override
  String get discoverCurrentServer => '当前服务器';

  @override
  String get discoverJoin => '加入';

  @override
  String get directChatTitle => '新建私聊';

  @override
  String get directChatSearchHint => '@user:example.com 或昵称';

  @override
  String get directChatSearchPrompt => '按 Matrix ID 或昵称搜索，发起私聊。';

  @override
  String get directChatNoUsersFound => '未找到用户。';

  @override
  String get newRoomNameRequired => '请输入房间名称';

  @override
  String get newRoomCreateFailed => '无法创建房间';

  @override
  String get newDirectChatCreateFailed => '无法发起聊天';

  @override
  String get discoverJoinFailed => '无法加入房间';

  @override
  String get newRoomTitle => '新建房间';

  @override
  String get newRoomName => '房间名称';

  @override
  String get newRoomAddress => '房间地址';

  @override
  String get newRoomAddressHint => 'local-part 或 #local-part:server';

  @override
  String get newRoomDescription => '房间描述';

  @override
  String get newRoomPublish => '发布到房间目录';

  @override
  String get newRoomPublishSubtitle => '让其他人能在房间目录中找到此房间';

  @override
  String get newRoomEncrypt => '加密消息';

  @override
  String get newRoomEncryptSubtitle => '房间创建后通常无法关闭加密。';

  @override
  String get newRoomCreating => '正在创建…';

  @override
  String get newRoomCreate => '创建房间';

  @override
  String get newRoomInviteUsers => '邀请用户';

  @override
  String get newRoomSearchInvitee => '搜索要邀请的用户';

  @override
  String get loginSubtitle => '登录你的 Matrix 账号';

  @override
  String get loginOr => '或';

  @override
  String get loginServerLabel => '服务器名称或 URL';

  @override
  String get loginServerRequired => '请输入服务器名称或 URL';

  @override
  String get loginContinue => '继续';

  @override
  String get loginSignIn => '登录';

  @override
  String get loginServer => '服务器';

  @override
  String get loginNoMethodsTitle => '未找到支持的登录方式';

  @override
  String get loginNoMethodsMessage => '此服务器不支持密码登录或单点登录。';

  @override
  String get loginPasswordSection => '密码登录';

  @override
  String get loginUsername => '用户名';

  @override
  String get loginUsernameRequired => '请输入用户名';

  @override
  String get loginPassword => '密码';

  @override
  String get loginPasswordRequired => '请输入密码';

  @override
  String get loginShowPassword => '显示密码';

  @override
  String get loginHidePassword => '隐藏密码';

  @override
  String get loginFailed => '登录失败';

  @override
  String get loginServerUnreachable => '无法连接到此服务器';

  @override
  String get loginInsecureTitle => '连接未加密';

  @override
  String loginInsecurePlaintext(String homeserver) {
    return '$homeserver 不使用 HTTPS。你的密码以及本应用发给服务器的其他内容都将以未加密方式传输，同一网络中的其他人可能读取或篡改它们。\n\n只有在信任此网络和服务器时才继续。';
  }

  @override
  String loginInsecureDowngraded(String server, String homeserver) {
    return '$server 是通过 HTTPS 找到的，但它指定的主服务器 $homeserver 不使用 HTTPS。你的密码以及本应用发给服务器的其他内容将以未加密方式传输，同一网络中的其他人可能读取或篡改它们。\n\n只有在信任此网络和服务器时才继续。';
  }

  @override
  String get loginInsecureContinue => '不加密继续';

  @override
  String get loginIncorrectCredentials => '用户名或密码不正确';

  @override
  String get loginBrowserSuccessTitle => '登录成功';

  @override
  String get loginBrowserSuccessMessage => '可以关闭此标签页并返回 Meteor。';

  @override
  String get loginBrowserFailureTitle => '登录失败';

  @override
  String get loginBrowserFailureMessage => '可以关闭此标签页，然后在 Meteor 中重试。';

  @override
  String get loginServerRefused => '服务器拒绝了此次登录。如果一直这样，请联系服务器管理员。';

  @override
  String get loginSlidingSyncUnsupported =>
      '此服务器不支持 Meteor 所需的 sliding sync。请联系服务器管理员启用，或换用其他服务器。';

  @override
  String get loginBrowserLaunchFailed => '无法打开浏览器进行 OAuth 登录';

  @override
  String get loginSsoSection => '单点登录';

  @override
  String get loginListSeparator => '、';

  @override
  String get loginWaitingForBrowser => '正在等待浏览器…';

  @override
  String get loginNotificationChannel => '登录';

  @override
  String get loginFinishing => '正在完成登录…';

  @override
  String get loginContinueWithSso => '使用单点登录继续';

  @override
  String get loginCreateAccount => '创建账号';

  @override
  String loginContinueWithProvider(String provider) {
    return '使用 $provider 继续';
  }

  @override
  String get loginCompleteInBrowser => '请在浏览器中完成登录，然后返回 Meteor。';

  @override
  String get notificationNewMessage => '新消息';

  @override
  String notificationMentionBody(String body) {
    return '@ $body';
  }

  @override
  String notificationSenderBody(String sender, String message) {
    return '$sender：$message';
  }

  @override
  String get notificationGenericBody => '你有一条新消息';

  @override
  String get notificationChannelName => '消息';

  @override
  String get notificationChannelDescription => '新的聊天消息';

  @override
  String get notificationReplyAction => '回复';

  @override
  String get notificationReplyHint => '输入回复';

  @override
  String get notificationMarkReadAction => '标为已读';

  @override
  String get notificationYou => '你';

  @override
  String notificationReplyNotSent(String text) {
    return '尚未发送，打开聊天查看：$text';
  }

  @override
  String get notificationOpenAction => '打开';

  @override
  String appBadgeDescription(int count) {
    return '$count 条未读消息';
  }

  @override
  String messageReadBy(int count) {
    return '$count 人已读';
  }

  @override
  String get messageAddedToStickers => '已添加到你的贴纸';

  @override
  String get messageAddToStickersFailed => '无法添加到你的贴纸';

  @override
  String get messageCopied => '消息已复制';

  @override
  String get messageActionCopyLink => '复制链接';

  @override
  String get permalinkCopied => '链接已复制';

  @override
  String get permalinkCopyFailed => '无法复制链接';

  @override
  String get messageActionReply => '回复';

  @override
  String get messageActionReplyInThread => '在讨论串中回复';

  @override
  String get messageActionReplyPrivately => '私聊回复';

  @override
  String messagePrivateReplyQuoteHeader(String sender, String room) {
    return '$sender 在「$room」中说：';
  }

  @override
  String get messageActionSaveImage => '保存';

  @override
  String get messageActionCopyImage => '复制图片';

  @override
  String get messageImageCopyFailed => '无法复制图片';

  @override
  String get messageActionCopy => '复制';

  @override
  String get messageActionSelectText => '选择文本';

  @override
  String get messageActionForward => '转发';

  @override
  String get messageActionSelect => '选择';

  @override
  String get messageActionPin => '置顶';

  @override
  String get messageActionUnpin => '取消置顶';

  @override
  String get messageActionAddToStickers => '添加到我的贴纸';

  @override
  String get messageActionTranscribe => '语音转文字';

  @override
  String get messageActionMore => '更多';

  @override
  String get messageActionReport => '举报';

  @override
  String get messageActionDelete => '删除';

  @override
  String get messageReportTitle => '要举报此消息吗？';

  @override
  String get messageReportExplanation => '此消息及你填写的理由将发送给你所在主服务器的管理员。';

  @override
  String get messageReportReasonLabel => '理由（可选）';

  @override
  String get messageReportReasonHint => '说明此消息为何不当';

  @override
  String get messageReportConfirm => '举报';

  @override
  String get messageReported => '已举报消息';

  @override
  String get messageReportFailed => '无法举报消息';

  @override
  String roomReportTitle(String roomName) {
    return '要举报 $roomName 吗？';
  }

  @override
  String get roomReportExplanation => '此房间及你填写的理由将发送给你所在主服务器的管理员。';

  @override
  String get roomReportReasonHint => '说明此房间为何不当';

  @override
  String get roomReportAlsoLeave => '同时退出房间';

  @override
  String get roomReport => '举报房间';

  @override
  String get roomReported => '已举报房间';

  @override
  String get roomReportFailed => '无法举报房间';

  @override
  String get messageResendFailed => '无法重新发送消息';

  @override
  String get messageDiscardFailed => '无法丢弃消息';

  @override
  String get messageDeleteFailed => '无法删除消息';

  @override
  String get messagePinFailed => '无法置顶消息';

  @override
  String get messageUnpinFailed => '无法取消置顶消息';

  @override
  String get messageCopyEntire => '复制整条消息';

  @override
  String get messageSelectTextHint => '长按一个词，然后拖动选择手柄。';

  @override
  String get messagePollEnd => '结束投票';

  @override
  String messagePollVotes(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 票',
    );
    return '$_temp0';
  }

  @override
  String messagePollEnded(String votes) {
    return '投票已结束 · $votes';
  }

  @override
  String get messagePollResultsHidden => '投票结束后才会显示结果';

  @override
  String get messageMoreEmojis => '更多表情';

  @override
  String get messageReactWithEmoji => '用表情回应';

  @override
  String get messageCustomEmojiTab => '自定义';

  @override
  String get messageSending => '发送中';

  @override
  String get messageNotDeliveredShowOptions => '发送失败。显示选项。';

  @override
  String get messageWaitingToSendShowOptions => '等待发送。显示选项。';

  @override
  String get messageNotDeliveredTapToRetry => '发送失败 · 点按重试';

  @override
  String messageHeldBackIdentityChanged(String name) {
    return '未发送：$name 的身份已变更';
  }

  @override
  String messageHeldBackIdentitiesChanged(int count) {
    return '未发送：$count 位成员的身份已变更';
  }

  @override
  String get messageHeldBackIdentityChangedHint =>
      '你曾验证过 TA，新身份不会收到你的密钥。在资料页重新验证或撤销验证后，可以重新发送。';

  @override
  String get unsentChangeDiscard => '放弃这次更改';

  @override
  String messageHeldBackReview(String name) {
    return '查看 $name';
  }

  @override
  String messageDeleteTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '要删除 $count 条消息吗？',
    );
    return '$_temp0';
  }

  @override
  String messageDeleteExplanation(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '将为此房间内的所有人删除，且无法撤销。',
    );
    return '$_temp0';
  }

  @override
  String messageReadIndicator(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 人已读。显示已读成员。',
    );
    return '$_temp0';
  }

  @override
  String messageReadAt(String time) {
    return '已读于 $time';
  }

  @override
  String get messageReadNoTime => '已读';

  @override
  String messageReadDirectIndicator(String status) {
    return '$status。显示已读成员。';
  }

  @override
  String get messagePinned => '已置顶';

  @override
  String get messageEdited => '已编辑';

  @override
  String get messageEditedShowHistory => '已编辑，查看编辑记录';

  @override
  String get messageEditHistory => '编辑记录';

  @override
  String get messageEditHistoryLoadFailed => '无法加载编辑记录';

  @override
  String get messageVersionOriginal => '原始版本';

  @override
  String get messageVersionNoText => '没有文字';

  @override
  String get messageVersionCurrent => '当前版本';

  @override
  String get messageOriginal => '原消息';

  @override
  String get messageNotLoaded => '消息未加载';

  @override
  String get messageReplyLoading => '正在加载消息…';

  @override
  String get messageReplyUnavailable => '无法加载原消息';

  @override
  String get messageJumpToReplied => '跳转到被回复的消息';

  @override
  String get transcriptionUnavailable => '无法转文字';

  @override
  String get transcriptionTitle => '转文字结果';

  @override
  String get audioUnableToLoad => '无法加载';

  @override
  String get audioLoading => '正在加载音频…';

  @override
  String messageOpenProfileOf(String name) {
    return '打开 $name 的个人资料';
  }

  @override
  String get messageAvatarProfile => '个人资料';

  @override
  String get messageAvatarMention => '提及';

  @override
  String get messageFileSendFailed => '无法发送文件';

  @override
  String get messageFileEmpty => '无法发送空文件';

  @override
  String messageFileReplyingTo(String name) {
    return '回复 $name';
  }

  @override
  String get messageFileSend => '发送';

  @override
  String get messageFileSaveFailed => '无法保存文件';

  @override
  String get messageFileChooseLocationFailed => '无法选择保存位置';

  @override
  String get messageFileChoosingLocation => '正在选择保存位置…';

  @override
  String messageFileDownload(String fileName) {
    return '下载 $fileName';
  }

  @override
  String messageFileTypeByExtension(String extension) {
    return '$extension 文件';
  }

  @override
  String get messageFileTypeText => '文本文件';

  @override
  String get messageFileTypeAudio => '音频文件';

  @override
  String get messageFileTypeVideo => '视频文件';

  @override
  String get messageFileTypeImage => '图片文件';

  @override
  String get messageFileTypeGeneric => '文件';

  @override
  String get imageEditorDiscardTitle => '要放弃编辑吗？';

  @override
  String get imageEditorDiscardMessage => '离开后，你的更改将会丢失。';

  @override
  String get imageEditorStay => '留下';

  @override
  String get imageEditorExit => '离开';

  @override
  String get imageEditorExportFailed => '无法导出图片';

  @override
  String get imageEditorRestoreFailed => '无法恢复编辑记录';

  @override
  String get imageEditorEditFailed => '无法编辑图片';

  @override
  String get imageEditorCropFailed => '无法裁剪图片';

  @override
  String get imageEditorBack => '返回';

  @override
  String get imageEditorMoveCanvas => '移动画布';

  @override
  String get imageEditorDoodle => '画笔';

  @override
  String get imageEditorCrop => '裁剪';

  @override
  String get imageEditorApplyCrop => '应用裁剪';

  @override
  String get imageEditorUndo => '撤销';

  @override
  String get imageEditorRedo => '重做';

  @override
  String get imageEditorRotateRight => '向右旋转';

  @override
  String get imageEditorFlipHorizontal => '水平翻转';

  @override
  String get imageEditorFlipVertical => '垂直翻转';

  @override
  String get imageEditorZoomOut => '缩小';

  @override
  String get imageEditorFitToViewport => '适应窗口';

  @override
  String get imageEditorZoomIn => '放大';

  @override
  String get imageEditorDoodleColor => '画笔颜色';

  @override
  String get imageEditorMosaic => '马赛克';

  @override
  String get imageEditorMosaicBrushSize => '笔刷粗细';

  @override
  String get imagePackUnsupportedFormat => '不支持此图片格式';

  @override
  String get imagePackLoadFailed => '无法加载贴纸和表情';

  @override
  String get imagePackUpdateFailed => '无法更新你的贴纸包';

  @override
  String imagePackRemoveTitle(String shortcode) {
    return '要移除 :$shortcode: 吗？';
  }

  @override
  String get imagePackRemoveMessage => '它将不再出现在你的贴纸和表情中。已使用它的消息不受影响。';

  @override
  String get imagePackStickers => '贴纸';

  @override
  String get imagePackEmoji => '表情';

  @override
  String get imagePackSticker => '贴纸';

  @override
  String get imagePackDismiss => '关闭';

  @override
  String get imagePackSourceUser => '你的个人表情包 · 长按可移除';

  @override
  String get imagePackSourceRoom => '房间表情包';

  @override
  String get imagePackSourceGlobal => '已在所有房间启用的房间表情包';

  @override
  String get imagePackAllRooms => '所有房间';

  @override
  String get imagePackAddToMyPack => '添加到我的表情包';

  @override
  String imagePackEmptyTitle(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'stickers': '还没有贴纸',
      'other': '还没有自定义表情',
    });
    return '$_temp0';
  }

  @override
  String get imagePackEmptyEditable =>
      '从设备中添加图片，或长按别人发送的贴纸并选择“添加到我的贴纸”。房间表情包也会显示在这里。';

  @override
  String imagePackEmptyReadOnly(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'stickers': '此表情包中没有贴纸。',
      'other': '此表情包中没有自定义表情。',
    });
    return '$_temp0';
  }

  @override
  String get imagePackAddSticker => '添加贴纸';

  @override
  String get imagePackAddEmoji => '添加表情';

  @override
  String get imagePackShortcode => '短代码';

  @override
  String get imagePackShortcodeHelper => '在两个冒号之间输入即可作为表情使用';

  @override
  String get imagePackAdd => '添加';

  @override
  String get imagePackSearchCustomEmoji => '搜索自定义表情';

  @override
  String get imagePackSearchHint => ':短代码:';

  @override
  String get imagePackNoCustomEmoji =>
      '还没有自定义表情。此房间的表情包、你的个人表情包以及你在所有房间启用的表情包都会显示在这里。';

  @override
  String imagePackNoCustomEmojiMatch(String query) {
    return '没有与“$query”匹配的自定义表情。';
  }

  @override
  String get transcriptionPreparing => '正在准备音频…';

  @override
  String get transcriptionInProgress => '正在使用 Apple 语音识别转文字…';

  @override
  String get transcriptionNoSpeech => '未检测到语音。';

  @override
  String get transcriptionFailed => '无法将此音频转为文字。';

  @override
  String get transcriptionAudioUnavailable => '无法加载音频。';

  @override
  String get transcriptionAudioTimeout => '音频加载超时。';

  @override
  String get transcriptionPermissionDenied => '语音识别权限被拒绝。';

  @override
  String get transcriptionSpeechUnavailable => '语音识别暂时不可用。';

  @override
  String get transcriptionOnDeviceUnsupported => '此设备不支持在本机转写这种语言。';

  @override
  String get transcriptionDictationDisabled =>
      '在本机转写需要听写功能，但系统设置中已关闭听写。可以在系统设置中打开。';

  @override
  String get transcriptionLanguageUnsupported => '语音识别不支持这种语言。';

  @override
  String get galleryImageStillLoading => '图片仍在加载中';

  @override
  String get galleryBack => '返回';

  @override
  String get galleryShare => '分享';

  @override
  String get galleryImageTooLarge => '图片太大，无法在此显示。可保存后用其他应用打开。';

  @override
  String get spoilerTapToReveal => '剧透内容，点按显示';

  @override
  String spoilerWithReasonTapToReveal(String reason) {
    return '剧透：$reason，点按显示';
  }

  @override
  String get spoilerImageTapToReveal => '剧透图片，点按显示';

  @override
  String spoilerImageWithReasonTapToReveal(String reason) {
    return '剧透图片：$reason，点按显示';
  }

  @override
  String get spoilerLabel => '剧透';

  @override
  String spoilerLabelWithReason(String reason) {
    return '剧透：$reason';
  }

  @override
  String messageTableSemantics(int rows, int columns) {
    return '表格，共 $rows 行 $columns 列';
  }

  @override
  String get messageDetailsFallbackSummary => '详细信息';

  @override
  String get messageCustomEmoji => '自定义表情';

  @override
  String get messagePreviewSticker => '贴纸';

  @override
  String get messagePreviewImage => '图片';

  @override
  String get messagePreviewVideo => '视频';

  @override
  String messagePreviewStickerWithDescription(String description) {
    return '$description 贴纸';
  }

  @override
  String get messagePreviewVoiceMessage => '语音消息';

  @override
  String get messagePreviewAudio => '音频';

  @override
  String messagePreviewFile(String fileName) {
    return '文件：$fileName';
  }

  @override
  String get messagePreviewAttachment => '附件';

  @override
  String messagePreviewPoll(String question) {
    return '投票：$question';
  }

  @override
  String messagePreviewReaction(String reaction, String message) {
    return '用 $reaction 回应了你的消息“$message”';
  }

  @override
  String messagePreviewReactionBy(
    String sender,
    String reaction,
    String message,
  ) {
    return '$sender 用 $reaction 回应了你的消息“$message”';
  }

  @override
  String messageEmote(String sender, String message) {
    return '* $sender $message';
  }

  @override
  String get messagePreviewGeneric => '消息';

  @override
  String get messagePreviewUnableToDecrypt => '无法解密消息';

  @override
  String get messagePreviewEncrypted => '加密消息';

  @override
  String get messagePreviewDeleted => '消息已删除';

  @override
  String get messageDeletedByYou => '你删除了一条消息';

  @override
  String messageDeletedOthersByYou(String sender) {
    return '你删除了 $sender 的消息';
  }

  @override
  String messageDeletedOwnBy(String name) {
    return '$name 删除了一条消息';
  }

  @override
  String messageDeletedOthersBy(String name, String sender) {
    return '$name 删除了 $sender 的消息';
  }

  @override
  String messageDeletedWithReason(String deletion, String reason) {
    return '$deletion，原因：$reason';
  }

  @override
  String get callStartVoice => '发起语音通话';

  @override
  String get callJoin => '加入通话';

  @override
  String get callReturn => '返回通话';

  @override
  String get callOpenSlotTitle => '此房间尚未开启通话';

  @override
  String get callOpenSlotBody => '开启后，所有成员都可以发起和加入通话。';

  @override
  String get callOpenSlotAction => '开启通话';

  @override
  String get callOpenSlotFailed => '无法开启通话';

  @override
  String get callUnavailableTitle => '无法通话';

  @override
  String get callNotOpened => '管理员尚未开启通话。';

  @override
  String get callKeptOut => '你在此房间的角色不能加入通话。';

  @override
  String get callUnknownEncryption => '此房间的通话使用了 Meteor 不支持的加密方式。';

  @override
  String get callNoSfu => '你的服务器不支持通话。';

  @override
  String get callIncomingVoice => '语音来电';

  @override
  String callIncomingInRoom(String room) {
    return '$room 中的通话';
  }

  @override
  String get callAnswer => '接听';

  @override
  String get callDecline => '拒绝';

  @override
  String get callChannelRinging => '来电';

  @override
  String get callChannelOngoing => '进行中的通话';

  @override
  String get callCalling => '正在呼叫…';

  @override
  String get callWaiting => '正在等待其他人…';

  @override
  String get callConnecting => '正在连接…';

  @override
  String get callReconnecting => '正在重新连接…';

  @override
  String get callEnded => '通话已结束';

  @override
  String callEndOthersLeft(String name) {
    return '$name 已挂断';
  }

  @override
  String get callEndRemovedElsewhere => '通话已在其他设备上结束';

  @override
  String get callEndSlotClosed => '此房间的通话已关闭';

  @override
  String callEndDeclined(String name) {
    return '$name 已拒绝';
  }

  @override
  String get callEndUnanswered => '无人接听';

  @override
  String callSfu(String host) {
    return '经由 $host 连接';
  }

  @override
  String get callSfuExplanation => '此服务器转发通话的音频，能看到你的 IP 地址。';

  @override
  String get callMediaNotEncrypted => '媒体未加密';

  @override
  String get callMediaNotEncryptedDetails => '此房间未加密，通话的音频以未加密的形式经过服务器。';

  @override
  String get callPeerUnverified => '对方设备未验证';

  @override
  String get callPeerUnverifiedDetails => '对方没有设置交叉签名，无法确认这台设备属于对方。';

  @override
  String callPeerUndecryptable(String name) {
    return '无法解密 $name 的声音';
  }

  @override
  String get callPeerMuted => '已静音';

  @override
  String get callMute => '静音';

  @override
  String get callUnmute => '取消静音';

  @override
  String get callHangUp => '挂断';

  @override
  String get callAudioDevices => '音频设备';

  @override
  String get callAudioOutput => '扬声器';

  @override
  String get callAudioInput => '麦克风';

  @override
  String get callSystemDevice => '跟随系统';

  @override
  String get callNoSpeaker => '没有找到扬声器';

  @override
  String get callNoMicrophone => '没有找到麦克风';

  @override
  String get callMinimize => '收起通话';

  @override
  String get callRouteEarpiece => '听筒';

  @override
  String get callRouteSpeaker => '免提';

  @override
  String get callRouteRefused => '无法切换到这个音频输出。';

  @override
  String get callRouteWiredHeadset => '有线耳机';

  @override
  String get callClose => '关闭';

  @override
  String get callOpenChat => '打开聊天';

  @override
  String get callLearnMore => '了解详情';

  @override
  String get callIncomingTitle => '来电';

  @override
  String callMiniInCall(String duration) {
    return '通话中 $duration';
  }

  @override
  String callIncomingShortcuts(String answer, String decline) {
    return '$answer 接听 · $decline 拒绝';
  }

  @override
  String get callRetry => '重试';

  @override
  String get callMicrophoneDenied => 'Meteor 没有麦克风权限，对方听不到你的声音。';

  @override
  String get callAllowMicrophone => '允许使用麦克风';

  @override
  String get callMicrophoneFailed => '无法使用麦克风。';

  @override
  String get callJoinFailed => '无法加入通话';

  @override
  String get callNoAudioService => '没有运行声音服务，无法通话。';

  @override
  String get callSessionFailed => '无法进入通话';

  @override
  String get callSfuUnreachable => '无法连接通话服务器';

  @override
  String get callReplaced => '通话已被其他设备接管';

  @override
  String get callMediaFailed => '无法启动通话音频';

  @override
  String callWith(String name) {
    return '与 $name 通话中';
  }

  @override
  String get callStartVideo => '发起视频通话';

  @override
  String get callJoinVideo => '开启摄像头加入';

  @override
  String get callSelf => '你';

  @override
  String get callUnknownParticipant => '未知参与者';

  @override
  String get callUnknownParticipantDetails => '不是这次通话的成员';

  @override
  String callUnknownParticipants(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '通话中有 $count 位未知参与者',
    );
    return '$_temp0';
  }

  @override
  String get callUnknownParticipantsDetails =>
      '通话服务器上有他们的媒体，但本房间没有成员认领，所以不知道是谁发送的。';

  @override
  String get callTileNoMedia => '正在连接媒体…';

  @override
  String get callTileSpeaking => '正在说话';

  @override
  String get callTileUndecryptable => '无法解密媒体';

  @override
  String get callTilePin => '放大显示';

  @override
  String get callTileUnpin => '显示所有人';

  @override
  String get callEndEveryoneLeft => '其他人都已离开';

  @override
  String get callCameraFailed => '无法使用摄像头。';

  @override
  String get callCameraOn => '开启摄像头';

  @override
  String get callCameraOff => '关闭摄像头';

  @override
  String get callSwitchCamera => '切换摄像头';

  @override
  String get callDevices => '设备';

  @override
  String get callCamera => '摄像头';

  @override
  String callInRoom(String room) {
    return '$room 的通话';
  }

  @override
  String get shortcutsToggleCamera => '在通话中开启或关闭摄像头';

  @override
  String get shortcutsCallsSection => '通话';

  @override
  String get shortcutsAnswerCall => '接听来电';

  @override
  String get shortcutsDeclineCall => '拒绝来电';

  @override
  String get shortcutsToggleMute => '通话中静音或取消静音';

  @override
  String get messagePreviewIncomingCall => '来电';

  @override
  String messagePreviewCall(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频通话',
      'other': '语音通话',
    });
    return '$_temp0';
  }

  @override
  String callTileOngoing(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频通话中',
      'other': '语音通话中',
    });
    return '$_temp0';
  }

  @override
  String callTileMissed(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '未接视频通话',
      'other': '未接语音通话',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclined(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '已拒绝视频通话',
      'other': '已拒绝语音通话',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclinedByOthers(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频通话被拒绝',
      'other': '语音通话被拒绝',
    });
    return '$_temp0';
  }

  @override
  String callTileNoAnswer(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频通话无人接听',
      'other': '语音通话无人接听',
    });
    return '$_temp0';
  }

  @override
  String callTileStartedBy(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '由你发起',
      'other': '由 $name 发起',
    });
    return '$_temp0';
  }

  @override
  String callTileDeclinedBy(String names) {
    return '$names 已拒绝';
  }

  @override
  String callTileParticipants(String names) {
    return '参与者：$names';
  }

  @override
  String get callTileYou => '你';

  @override
  String get callTileNameSeparator => '、';

  @override
  String get callTileFactSeparator => ' · ';

  @override
  String get callTileJoin => '加入';

  @override
  String get callTileHangUp => '挂断';

  @override
  String get messagePreviewSending => '正在发送…';

  @override
  String roomEventMemberJoined(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你加入了房间',
      'other': '$name 加入了房间',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberLeft(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你离开了房间',
      'other': '$name 离开了房间',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberInvited(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你邀请了 $target',
      'target': '$sender 邀请了你',
      'other': '$sender 邀请了 $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationAccepted(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你接受了邀请',
      'other': '$name 接受了邀请',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationRejected(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你拒绝了邀请',
      'other': '$name 拒绝了邀请',
    });
    return '$_temp0';
  }

  @override
  String roomEventInvitationRevoked(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你撤回了对 $target 的邀请',
      'target': '$sender 撤回了对你的邀请',
      'other': '$sender 撤回了对 $target 的邀请',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberKicked(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你将 $target 移出了房间',
      'target': '$sender 将你移出了房间',
      'other': '$sender 将 $target 移出了房间',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberBanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你封禁了 $target',
      'target': '$sender 封禁了你',
      'other': '$sender 封禁了 $target',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberUnbanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你解除了对 $target 的封禁',
      'target': '$sender 解除了对你的封禁',
      'other': '$sender 解除了对 $target 的封禁',
    });
    return '$_temp0';
  }

  @override
  String roomEventMemberKickedAndBanned(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你将 $target 移出并封禁',
      'target': '$sender 将你移出并封禁',
      'other': '$sender 将 $target 移出并封禁',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockRequested(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你请求加入房间',
      'other': '$name 请求加入房间',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockAccepted(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你同意了 $target 的加入请求',
      'target': '$sender 同意了你的加入请求',
      'other': '$sender 同意了 $target 的加入请求',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockRetracted(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你撤回了加入请求',
      'other': '$name 撤回了加入请求',
    });
    return '$_temp0';
  }

  @override
  String roomEventKnockDenied(
    String perspective,
    String sender,
    String target,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'sender': '你拒绝了 $target 的加入请求',
      'target': '$sender 拒绝了你的加入请求',
      'other': '$sender 拒绝了 $target 的加入请求',
    });
    return '$_temp0';
  }

  @override
  String roomEventDisplayNameChanged(
    String perspective,
    String name,
    String newName,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你将昵称改为 $newName',
      'other': '$name 将昵称改为 $newName',
    });
    return '$_temp0';
  }

  @override
  String roomEventDisplayNameRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你移除了昵称',
      'other': '$name 移除了昵称',
    });
    return '$_temp0';
  }

  @override
  String roomEventAvatarChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你更换了头像',
      'other': '$name 更换了头像',
    });
    return '$_temp0';
  }

  @override
  String roomEventAvatarRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你移除了头像',
      'other': '$name 移除了头像',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomCreated(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你创建了房间',
      'other': '$name 创建了房间',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomNameChanged(
    String perspective,
    String name,
    String roomName,
  ) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你将房间名称改为 $roomName',
      'other': '$name 将房间名称改为 $roomName',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomNameRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你移除了房间名称',
      'other': '$name 移除了房间名称',
    });
    return '$_temp0';
  }

  @override
  String roomEventTopicChanged(String perspective, String name, String topic) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你将房间话题改为 $topic',
      'other': '$name 将房间话题改为 $topic',
    });
    return '$_temp0';
  }

  @override
  String roomEventTopicRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你移除了房间话题',
      'other': '$name 移除了房间话题',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomAvatarChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你更换了房间头像',
      'other': '$name 更换了房间头像',
    });
    return '$_temp0';
  }

  @override
  String roomEventRoomAvatarRemoved(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你移除了房间头像',
      'other': '$name 移除了房间头像',
    });
    return '$_temp0';
  }

  @override
  String roomEventEncryptionEnabled(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你启用了端到端加密',
      'other': '$name 启用了端到端加密',
    });
    return '$_temp0';
  }

  @override
  String roomEventMessagePinned(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你置顶了一条消息',
      'other': '$name 置顶了一条消息',
    });
    return '$_temp0';
  }

  @override
  String roomEventMessageUnpinned(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你取消置顶了一条消息',
      'other': '$name 取消置顶了一条消息',
    });
    return '$_temp0';
  }

  @override
  String roomEventPinnedMessagesChanged(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你更改了置顶消息',
      'other': '$name 更改了置顶消息',
    });
    return '$_temp0';
  }

  @override
  String roomEventGeneric(String perspective, String name) {
    String _temp0 = intl.Intl.selectLogic(perspective, {
      'you': '你更新了房间',
      'other': '$name 更新了房间',
    });
    return '$_temp0';
  }

  @override
  String get spacesAddTooltip => '添加空间';

  @override
  String get spacesCreate => '创建空间';

  @override
  String get spacesCreateSubtitle => '把房间和成员组织在一起';

  @override
  String get spacesJoin => '加入空间';

  @override
  String get spacesJoinSubtitle => '浏览公开空间或输入地址';

  @override
  String get newSpaceTitle => '新建空间';

  @override
  String get newSpaceName => '空间名称';

  @override
  String get newSpaceTopic => '主题（可选）';

  @override
  String get newSpaceVisibility => '谁可以加入';

  @override
  String get newSpacePrivate => '私有';

  @override
  String get newSpacePublic => '公开';

  @override
  String get newSpacePrivateDescription => '只有你邀请的人可以加入此空间。';

  @override
  String get newSpacePublicDescription => '任何人都可以在目录中找到并加入此空间。';

  @override
  String get newSpaceAddress => '空间地址';

  @override
  String get newSpaceAddressHint => 'my-space';

  @override
  String get newSpaceCreate => '创建空间';

  @override
  String get newSpaceNameRequired => '空间名称不能为空';

  @override
  String get newSpaceCreateFailed => '无法创建空间';

  @override
  String get newSpaceChooseAvatar => '选择空间头像';

  @override
  String get spaceAddRoomsTooltip => '添加房间';

  @override
  String spaceAddToSpaceTitle(String spaceName) {
    return '添加到 $spaceName';
  }

  @override
  String get spaceAddExistingRooms => '添加已有房间';

  @override
  String get spaceAddExistingRoomsSubtitle => '你已加入的房间和空间';

  @override
  String get spaceCreateRoomInSpace => '新建房间';

  @override
  String get spaceCreateRoomInSpaceSubtitle => '新房间会添加到此空间';

  @override
  String spaceAddRoomsAction(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '添加 $count 个',
      zero: '添加',
    );
    return '$_temp0';
  }

  @override
  String get spaceAddRoomsEmpty => '没有其他可添加的房间。请先加入或创建房间。';

  @override
  String get spaceAddRoomsFailed => '无法把房间添加到空间';

  @override
  String get discoverSpacesTitle => '加入空间';

  @override
  String get discoverSpacesHint => '搜索空间，或输入 #地址 或 !ID';

  @override
  String get discoverRoomsHint => '搜索，或输入 #地址 或 !ID';

  @override
  String discoverSpaceSubtitle(String address) {
    return '空间 · $address';
  }

  @override
  String get discoverJoinSpaceFailed => '无法加入空间';

  @override
  String get discoverOpen => '打开';

  @override
  String get discoverEmptyDirectory => '这个目录里没有公开房间';

  @override
  String get discoverEmptySpaceDirectory => '这个目录里没有公开空间';

  @override
  String get discoverEmptyHint =>
      '可以按名称搜索，输入 #room:example.org 这样的地址，或者浏览其他服务器的目录。';

  @override
  String get discoverBrowseOtherServer => '浏览其他服务器';

  @override
  String discoverNoMatches(String query) {
    return '没有与“$query”匹配的房间';
  }

  @override
  String discoverNoSpaceMatches(String query) {
    return '没有与“$query”匹配的空间';
  }

  @override
  String get discoverClearServer => '回到当前服务器';

  @override
  String get roomLinkMessageHint => '链接指向这个房间里的一条消息。';

  @override
  String get roomLinkAcceptInvite => '接受邀请';

  @override
  String newRoomInSpaceTitle(String spaceName) {
    return '在 $spaceName 中新建房间';
  }

  @override
  String newRoomNotAddedToSpace(String spaceName) {
    return '房间已创建，但未能添加到 $spaceName';
  }

  @override
  String get settingsKeyboardShortcuts => '键盘快捷键';

  @override
  String get shortcutsTitle => '键盘快捷键';

  @override
  String get shortcutsDone => '完成';

  @override
  String get shortcutsNavigationSection => '导航';

  @override
  String get shortcutsOpenRoomSwitcher => '跳转到会话';

  @override
  String get shortcutsSearchRoom => '搜索本房间的消息';

  @override
  String get shortcutsJumpToDate => '跳转到本房间的某个日期';

  @override
  String get shortcutsFocusComposer => '回到消息输入框';

  @override
  String get shortcutsShowHelp => '显示键盘快捷键';

  @override
  String get shortcutsRoomSwitcherSection => '会话切换器';

  @override
  String get shortcutsMoveSelection => '移动选中项';

  @override
  String get shortcutsOpenSelection => '打开选中的会话';

  @override
  String get shortcutsClose => '关闭';

  @override
  String get shortcutsComposerSection => '消息输入框';

  @override
  String get shortcutsSend => '发送';

  @override
  String get shortcutsNewLine => '换行';

  @override
  String get shortcutsCancelReplyOrEdit => '取消回复或编辑';

  @override
  String get shortcutsFormattingSection => '格式';

  @override
  String get shortcutsFormattingNote => '作用于选中的文字。未选中文字时，链接快捷键会打开会话切换器。';

  @override
  String get shortcutsImageViewerSection => '图片查看器';

  @override
  String get shortcutsPreviousNextImage => '上一张或下一张图片';

  @override
  String get shortcutsSelectionSection => '选择消息';

  @override
  String get shortcutsClick => '点击';

  @override
  String get shortcutsSelectUpToClicked => '选中到所点消息为止的一段';

  @override
  String get shortcutsExtendSelection => '把选中范围扩大或缩小一条';

  @override
  String get shortcutsPreviousNextRoom => '上一个或下一个会话';

  @override
  String get shortcutsPreviousNextUnreadRoom => '上一个或下一个有未读消息的会话';

  @override
  String get shortcutsEditLastMessage => '编辑自己的上一条消息（输入框为空时）';

  @override
  String get shortcutsReplyToAdjacentMessage => '回复上一条或下一条消息';

  @override
  String get roomSwitcherHint => '跳转到会话';

  @override
  String get roomSwitcherNoResults => '没有匹配的会话';

  @override
  String get composeDraftTargetSender => '一条消息';

  @override
  String get roomTileDraftPrefix => '草稿：';

  @override
  String get roomTileTypingDirect => '正在输入';

  @override
  String roomTileTypingOne(String name) {
    return '$name 正在输入';
  }

  @override
  String roomTileTypingTwo(String first, String second) {
    return '$first 和 $second 正在输入';
  }

  @override
  String roomTileTypingMany(int count) {
    return '$count 人正在输入';
  }

  @override
  String chatHeaderMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String get composePendingEdit => '有一条编辑未提交';

  @override
  String get composeContinueEdit => '继续编辑';

  @override
  String get directorySearchFailed => '搜索失败';

  @override
  String get roomNotificationModeTitle => '通知';

  @override
  String get roomNotificationModeAllMessages => '所有消息';

  @override
  String get roomNotificationModeMentionsOnly => '仅提及';

  @override
  String get roomNotificationModeMute => '静音';

  @override
  String get roomNotificationModeSaveFailed => '无法更改此房间的通知设置';

  @override
  String get roomNotificationModeGloballyOff => '通知已在设置中关闭，所有房间都不会通知。';

  @override
  String get roomNotificationModeGloballyMentionsOnly =>
      '设置中已开启“此设备仅通知提及”，设为所有消息的房间在此设备上也只在提及你时通知。';

  @override
  String get roomTileMuted => '已静音';

  @override
  String get roomTileMentionsOnly => '仅提及';

  @override
  String get roomTileMute => '静音';

  @override
  String get roomTileUnmute => '取消静音';

  @override
  String get roomListFilterUnread => '未读';

  @override
  String get roomListFilterMentions => '提及';

  @override
  String get roomListFilterDirect => '私聊';

  @override
  String roomListFilterLabel(String label, int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$label $count',
      zero: '$label',
    );
    return '$_temp0';
  }

  @override
  String get roomListFilterNoUnread => '没有未读会话';

  @override
  String get roomListFilterNoMentions => '没有未读提及';

  @override
  String get roomListFilterNoDirect => '没有私聊';

  @override
  String get roomListFilterRooms => '房间';

  @override
  String get roomListFilterPinned => '置顶';

  @override
  String get roomListFilterLowPriority => '低优先级';

  @override
  String get roomListFilterInvites => '邀请';

  @override
  String get roomListFilterNoRooms => '没有房间';

  @override
  String get roomListFilterNoPinned => '没有置顶会话';

  @override
  String get roomListFilterNoLowPriority => '没有低优先级会话';

  @override
  String get roomListFilterNoInvites => '没有邀请';

  @override
  String get roomListFilterNoMatches => '没有同时符合这些筛选条件的会话';

  @override
  String get roomTileMarkLowPriority => '标为低优先级';

  @override
  String get roomTileRemoveLowPriority => '取消低优先级';

  @override
  String get roomTileMarkingLowPriority => '正在标为低优先级…';

  @override
  String get roomTileRemovingLowPriority => '正在取消低优先级…';

  @override
  String get roomListLowPriorityFailed => '无法更新低优先级状态';

  @override
  String get roomListFilterEmptyHint => '取消筛选即可查看全部会话。';

  @override
  String get roomListFolderEmpty => '此文件夹中没有会话';

  @override
  String get roomListFolderSaveFailed => '无法更新文件夹';

  @override
  String get roomListFolderDeleteFailed => '无法删除文件夹';

  @override
  String get roomFoldersTitle => '文件夹';

  @override
  String roomFoldersMessage(String roomName) {
    return '选择 $roomName 所在的文件夹。';
  }

  @override
  String get roomFoldersIntro =>
      '文件夹会以筛选项的形式显示在会话列表上方。它们保存在你的账号中，其他 Matrix 应用也能显示。';

  @override
  String get roomFolderNew => '新建文件夹';

  @override
  String get roomFolderEdit => '编辑文件夹';

  @override
  String get roomFolderDelete => '删除文件夹';

  @override
  String get roomFolderOptions => '文件夹选项';

  @override
  String get roomFolderAdd => '添加';

  @override
  String get roomFolderNameLabel => '名称';

  @override
  String get roomFolderNameHint => '例如：工作';

  @override
  String get roomFolderNameTooLong => '名称过长';

  @override
  String get roomFolderNameTaken => '已有同名文件夹';

  @override
  String get roomFolderChats => '会话';

  @override
  String roomFolderSelectedCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '已选 $count 个',
    );
    return '$_temp0';
  }

  @override
  String get roomFolderPickChatsHint => '至少选择一个会话';

  @override
  String roomFolderDeleteTitle(String name) {
    return '删除“$name”？';
  }

  @override
  String get roomFolderDeleteMessage =>
      '其中的会话仍会保留在列表中。在其他显示该文件夹的 Matrix 应用中，它也会被一并移除。';

  @override
  String get roomTileAddToFolder => '添加到文件夹';

  @override
  String get roomTileChangeFolders => '更改文件夹';

  @override
  String get roomTileMarkUnread => '标为未读';

  @override
  String get roomTileRemoveUnreadMark => '取消未读标记';

  @override
  String get roomTileMarkedUnread => '已标为未读';

  @override
  String get roomListMarkUnreadFailed => '无法更新未读标记';

  @override
  String get emojiGroupSmileysAndEmotion => '笑脸与情感';

  @override
  String get emojiGroupPeopleAndBody => '人物与身体';

  @override
  String get emojiGroupAnimalsAndNature => '动物与自然';

  @override
  String get emojiGroupFoodAndDrink => '食物与饮料';

  @override
  String get emojiGroupTravelAndPlaces => '旅行与地点';

  @override
  String get emojiGroupActivities => '活动';

  @override
  String get emojiGroupObjects => '物品';

  @override
  String get emojiGroupSymbols => '符号';

  @override
  String get emojiSearchHint => '搜索 emoji';

  @override
  String get emojiSearchNoResults => '没有找到 emoji';

  @override
  String get emojiSkinTones => '肤色';

  @override
  String get customEmojiTab => '我的';

  @override
  String get customEmojiTitle => '我的 emoji';

  @override
  String get customEmojiEmptyHint => '添加选择器里没有的 emoji，例如国旗';

  @override
  String get customEmojiAdd => '添加 emoji';

  @override
  String get customEmojiAddToMine => '添加到我的 emoji';

  @override
  String get customEmojiAlreadyMine => '已在我的 emoji 中';

  @override
  String get customEmojiRename => '修改名称';

  @override
  String get customEmojiMoveToFront => '移到最前';

  @override
  String get customEmojiUndo => '撤销';

  @override
  String get customEmojiInputHint => '输入或粘贴 emoji';

  @override
  String get customEmojiNotEmoji => '这不是 emoji';

  @override
  String get customEmojiAlreadyAdded => '已添加';

  @override
  String get customEmojiLabelHint => '名称或关键词（可选）';

  @override
  String get customEmojiAddButton => '添加';

  @override
  String get customEmojiEditHint => '拖动以调整顺序';

  @override
  String customEmojiRemoved(String emoji) {
    return '已移除 $emoji';
  }

  @override
  String customEmojiFull(int max) {
    return '我的 emoji 最多保存 $max 个';
  }

  @override
  String customEmojiTooMany(int remaining, int max) {
    return '最多保存 $max 个，还能添加 $remaining 个';
  }

  @override
  String get settingsEmojiSkinTone => '默认肤色';

  @override
  String get settingsEmojiSkinToneDescription => '在选择器中长按或右键单击 emoji 可选择其他肤色';

  @override
  String get settingsDoubleTapReaction => '双击回应';

  @override
  String get settingsDoubleTapReactionDescription => '双击消息即可回应，再次双击撤回';

  @override
  String get settingsDoubleTapReactionEmoji => '双击回应的 emoji';

  @override
  String get recentEmojiTab => '最近使用';

  @override
  String get settingsSendMessageShortcut => '发送消息';

  @override
  String settingsSendMessageShortcutOption(String send, String newLine) {
    return '$send 发送，$newLine 换行';
  }

  @override
  String get emojiSkinToneNone => '默认（黄色）';

  @override
  String get emojiSkinToneLight => '浅肤色';

  @override
  String get emojiSkinToneMediumLight => '中等偏浅肤色';

  @override
  String get emojiSkinToneMedium => '中等肤色';

  @override
  String get emojiSkinToneMediumDark => '中等偏深肤色';

  @override
  String get emojiSkinToneDark => '深肤色';

  @override
  String attachmentSendTitle(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '发送 $count 个附件',
      one: '发送附件',
    );
    return '$_temp0';
  }

  @override
  String get attachmentCaptionHint => '添加说明';

  @override
  String attachmentRemove(String name) {
    return '移除 $name';
  }

  @override
  String get attachmentEditImage => '编辑图片';

  @override
  String get attachmentUnnamed => '来自其他应用的文件';

  @override
  String get attachmentRemoveUnusable => '移除无法发送的附件后才能继续';

  @override
  String get attachmentDropHint => '松开即可发送文件';

  @override
  String get attachmentProblemMissing => '此文件已不存在';

  @override
  String get attachmentProblemStale => '对此文件的访问已失效，请重新添加。';

  @override
  String get attachmentProblemNotShared =>
      'Meteor 未获得访问此文件的授权。请从文件管理器拖入，或重新选择。';

  @override
  String get attachmentProblemPortalFailed => '无法通过桌面门户接收这些文件。请重试，或改为手动选择。';

  @override
  String get attachmentProblemPermission => '没有读取此文件的权限';

  @override
  String get attachmentProblemFolder => '不能发送文件夹';

  @override
  String get attachmentProblemUnreadable => '无法读取此文件';

  @override
  String get attachmentAddFailed => '无法添加附件';

  @override
  String get attachmentPasteUnreadable => '无法从剪贴板读取复制的图片';

  @override
  String get attachmentPasteUndecodable => '复制的图片已损坏或格式不受支持';

  @override
  String get attachmentPasteUnencodable => '复制的图片无法转换成可发送的格式';

  @override
  String get transferPreparingUpload => '等待上传…';

  @override
  String get transferPreparingDownload => '准备下载…';

  @override
  String get transferEncrypting => '正在加密…';

  @override
  String get transferUploading => '正在上传…';

  @override
  String get transferSending => '正在发送…';

  @override
  String get transferDownloading => '正在下载…';

  @override
  String get transferDecrypting => '正在解密…';

  @override
  String get transferSaving => '正在保存…';

  @override
  String get transferSent => '已发送';

  @override
  String get transferSaved => '已保存';

  @override
  String get transferCancelled => '已取消';

  @override
  String get transferWaitingToRetry => '上传中断，正在自动重试…';

  @override
  String get transferUploadFailed => '上传失败';

  @override
  String get transferDownloadFailed => '下载失败';

  @override
  String transferBytesOfTotal(String transferred, String total) {
    return '$transferred / $total';
  }

  @override
  String get transferFailureNetwork => '无法连接服务器';

  @override
  String get transferFailureTimeout => '服务器响应超时';

  @override
  String get transferFailureRateLimited => '服务器正在限制请求';

  @override
  String get transferFailureForbidden => '服务器不允许此操作';

  @override
  String get transferFailureSignedOut => '已退出登录，请重新登录';

  @override
  String get transferFailureNotFound => '服务器上已没有这个文件';

  @override
  String get transferFailureTooLarge => '文件超过服务器的大小限制';

  @override
  String get transferFailureServer => '服务器出错';

  @override
  String get transferFailureUnsupported => '服务器不支持此操作';

  @override
  String get transferFailureInvalid => '服务器未接受此请求';

  @override
  String get transferFailureDecryption => '文件已损坏或无法解密';

  @override
  String get transferFailureSaveDenied => '无法写入所选位置';

  @override
  String get transferFailureStorageFull => '存储空间不足';

  @override
  String get transferFailureFileChanged => '文件已改动或不存在';

  @override
  String get transferFailureUnknown => '出了点问题';

  @override
  String get transferCancel => '取消';

  @override
  String get transferRetry => '重试';

  @override
  String get transferDismiss => '从列表中移除';

  @override
  String get transfersTitle => '传输';

  @override
  String transfersButtonTooltip(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '传输，$count 个进行中',
      zero: '传输',
    );
    return '$_temp0';
  }

  @override
  String get transfersEmpty => '没有上传或下载';

  @override
  String get transfersClearFinished => '清除已结束';

  @override
  String transferFileFailedTapToRetry(String reason) {
    return '$reason，点按重试';
  }

  @override
  String get messageFileSaveCancelled => '未保存';

  @override
  String get messageFileExporting => '正在保存…';

  @override
  String get avatarCropTitle => '裁剪头像';

  @override
  String get avatarCropPreview => '头像预览';

  @override
  String get avatarCropHint => '拖动调整位置，双指捏合、滚动滚轮或拖动滑块缩放。';

  @override
  String get avatarCropAnimatedNote => '动图只会保存第一帧，作为静态头像。';

  @override
  String get avatarCropZoomIn => '放大';

  @override
  String get avatarCropZoomOut => '缩小';

  @override
  String avatarCropZoomValue(String zoom) {
    return '缩放 $zoom×';
  }

  @override
  String messageVideoPlay(String fileName) {
    return '播放视频 $fileName';
  }

  @override
  String get videoPlayerPreparing => '正在准备视频…';

  @override
  String get videoPlayerLoadFailed => '无法加载视频。';

  @override
  String get videoPlayerPlay => '播放';

  @override
  String get videoPlayerPause => '暂停';

  @override
  String get playbackMissingCodecsTitle => '缺少播放所需的解码器';

  @override
  String playbackMissingCodecsList(String codecs) {
    return '缺少：$codecs';
  }

  @override
  String get playbackInstallCodecsFlatpak => '请从 Flathub 安装解码器扩展，然后重试：';

  @override
  String get playbackInstallCodecsSystem =>
      '请用发行版的包管理器安装 GStreamer 插件 gst-libav、gst-plugins-good 和 gst-plugins-bad，然后重试。';

  @override
  String get playbackUnavailableTitle => '无法播放媒体';

  @override
  String get playbackUnavailableBody =>
      'Meteor 通过 GStreamer 播放媒体，但未能加载它。请安装 GStreamer 及 gst-plugins-base、gst-plugins-good，然后重启 Meteor。';

  @override
  String get playbackFailedTitle => '无法在此播放';

  @override
  String get playbackFailedBody => '可下载后用其他应用打开。';

  @override
  String get playbackTooLargeTitle => '文件太大，无法在此播放';

  @override
  String get playbackTooLargeBody => '可下载后用其他应用播放。';

  @override
  String get playbackDownload => '下载';

  @override
  String identityWarningChanged(String name) {
    return '$name 的身份已改变';
  }

  @override
  String identityWarningManyChanged(int count) {
    return '$count 位成员的身份已改变';
  }

  @override
  String get identityWarningVerifiedHint => '你曾验证过 TA。请重新验证；如果信任新身份，也可以直接确认。';

  @override
  String get identityWarningPinnedHint => '对方可能重置了加密身份。';

  @override
  String get identityWarningManyHint => '请逐一确认后再继续。';

  @override
  String get identityWarningVerificationRequested =>
      '已发送验证请求。对方接受并比对表情后，提示就会消失。';

  @override
  String get identityWarningVerifyAgain => '重新验证';

  @override
  String get identityWarningAcknowledge => '知道了';

  @override
  String get identityWarningReview => '查看';

  @override
  String get identityWarningAcknowledgeFailed => '无法接受新身份';

  @override
  String get userProfileWithdrawVerification => '撤销验证';

  @override
  String userProfileWithdrawVerificationConfirm(String name) {
    return '撤销对 $name 的验证？TA 的新身份将视为未验证，因此被拦下的消息可以重新发送。';
  }

  @override
  String get userProfileWithdrawVerificationConfirmAction => '撤销';

  @override
  String get userProfileWithdrawVerificationFailed => '无法撤销验证';

  @override
  String get memberIdentityVerified => '已验证';

  @override
  String get memberIdentityChanged => '身份已改变';

  @override
  String get memberIdentityAccept => '接受新身份';

  @override
  String get roomDetailsSecurity => '安全与隐私';

  @override
  String get roomSecurityTitle => '安全与隐私';

  @override
  String get roomSecurityLoadFailed => '无法加载安全设置';

  @override
  String get roomSecurityReadOnly => '你没有权限更改这些设置，但可以添加地址';

  @override
  String get roomSecurityAccessTitle => '谁可以加入';

  @override
  String get roomSecurityJoinInvite => '仅限受邀者';

  @override
  String get roomSecurityJoinInviteHelp => '只有受到邀请的人才能加入';

  @override
  String get roomSecurityJoinKnock => '申请加入';

  @override
  String get roomSecurityJoinKnockHelp => '任何人都可以申请加入，由成员决定是否邀请';

  @override
  String get roomSecurityJoinSpaces => '空间成员';

  @override
  String get roomSecurityJoinSpacesHelp => '你选择的空间中的成员无需邀请即可加入';

  @override
  String roomSecurityJoinSpacesChosen(String spaces) {
    return '$spaces 的成员无需邀请即可加入';
  }

  @override
  String get roomSecurityJoinKnockSpaces => '空间成员，或申请加入';

  @override
  String get roomSecurityJoinKnockSpacesHelp => '所选空间的成员无需邀请即可加入，其他人可以申请加入';

  @override
  String roomSecurityJoinKnockSpacesChosen(String spaces) {
    return '$spaces 的成员无需邀请即可加入，其他人可以申请加入';
  }

  @override
  String get roomSecurityJoinPublic => '任何人';

  @override
  String get roomSecurityJoinPublicHelp => '任何找到该房间的人都可以加入';

  @override
  String get roomSecurityJoinOther => '此房间使用了 Meteor 不认识的加入规则';

  @override
  String get roomSecurityChooseSpaces => '选择空间';

  @override
  String get roomSecurityChooseSpacesHelp => '这些空间的成员无需邀请即可加入。';

  @override
  String get roomSecurityNoSpaces => '你还没有加入任何空间。';

  @override
  String get roomSecurityJoinRuleFailed => '无法更改谁可以加入';

  @override
  String get roomSecurityHistoryTitle => '谁可以阅读历史消息';

  @override
  String get roomSecurityHistoryShared => '成员，包括加入前的消息';

  @override
  String get roomSecurityHistoryInvited => '成员，从受到邀请时开始';

  @override
  String get roomSecurityHistoryJoined => '成员，从加入时开始';

  @override
  String get roomSecurityHistoryWorldReadable => '任何人，无需加入';

  @override
  String get roomSecurityHistoryHelp => '更改只影响从现在起发送的消息。';

  @override
  String get roomSecurityHistoryFailed => '无法更改谁可以阅读历史消息';

  @override
  String get roomSecurityEncryptionTitle => '加密';

  @override
  String get roomSecurityEncryptionOn => '已启用端到端加密';

  @override
  String get roomSecurityEncryptionOnHelp => '只有成员的设备才能读取消息。加密无法关闭。';

  @override
  String get roomSecurityEncryptionUnknown => '正在确认房间是否已加密';

  @override
  String get roomSecurityEncryptionUnknownHelp => '服务器确认尚未加密后才能启用加密。';

  @override
  String get roomSecurityEncryptionEnable => '启用端到端加密';

  @override
  String get roomSecurityEncryptionEnableHelp => '加密一旦启用便无法关闭。';

  @override
  String get roomSecurityEncryptionConfirmTitle => '启用加密？';

  @override
  String get roomSecurityEncryptionConfirmBody =>
      '加密一旦启用，此房间便无法再关闭加密。\n\n只有成员的设备才能读取新消息。不支持加密的桥接和机器人将无法正常工作，服务器端搜索也无法找到这些消息。\n\n之后加入的人无法阅读之前的消息，除非有人与他们共享密钥。';

  @override
  String get roomSecurityEncryptionConfirm => '启用加密';

  @override
  String get roomSecurityEncryptionFailed => '无法启用加密';

  @override
  String get roomSecurityDirectoryTitle => '房间目录';

  @override
  String get roomSecurityDirectoryPublish => '发布到房间目录';

  @override
  String roomSecurityDirectoryPublishHelp(String server) {
    return '其他人可以在 $server 的房间目录中搜索到此房间';
  }

  @override
  String get roomSecurityDirectoryUnknown => '无法确认房间是否已发布';

  @override
  String get roomSecurityDirectoryFailed => '无法更改房间目录中的发布状态';

  @override
  String get roomSecurityAddressesTitle => '地址';

  @override
  String get roomSecurityAddressesEmpty => '此房间还没有地址';

  @override
  String roomSecurityAddressesUnknown(String server) {
    return '无法加载 $server 上的地址';
  }

  @override
  String get roomSecurityMainAddress => '主地址';

  @override
  String get roomSecurityMakeMainAddress => '设为主地址';

  @override
  String roomSecurityAddressActions(String address) {
    return '$address 的操作';
  }

  @override
  String get roomSecurityMainAddressFailed => '无法更改主地址';

  @override
  String roomSecurityRemoveAddressFailed(String address) {
    return '无法移除 $address';
  }

  @override
  String get roomSecurityAddAddress => '添加地址';

  @override
  String get roomSecurityAddressLabel => '地址';

  @override
  String get roomSecurityAddressMalformed => '地址不能包含空格、# 或 :';

  @override
  String get roomSecurityAddressTaken => '此地址已被占用';

  @override
  String get roomSecurityAddAddressFailed => '无法添加地址';

  @override
  String roomSecurityAddedNotMain(String address) {
    return '已添加 $address，但无法设为主地址';
  }

  @override
  String get roomSecurityAdd => '添加';

  @override
  String get roomDetailsRoles => '角色与权限';

  @override
  String get rolesTitle => '角色与权限';

  @override
  String get rolesLoadFailed => '无法加载角色与权限';

  @override
  String get rolesReadOnly => '你没有权限更改角色与权限';

  @override
  String get rolesAdminsTitle => '管理员';

  @override
  String get rolesModeratorsTitle => '协管员';

  @override
  String get rolesNoAdmins => '没有管理员';

  @override
  String get rolesNoModerators => '没有协管员';

  @override
  String get rolesMembersLoadFailed => '无法加载管理员和协管员';

  @override
  String get rolesYou => '你';

  @override
  String rolesMemberActions(String name) {
    return '$name 的角色操作';
  }

  @override
  String get rolesRemoveRole => '移除角色';

  @override
  String rolesRemoveRoleFailed(String name) {
    return '无法移除 $name 的角色';
  }

  @override
  String get rolesRemoveOwnRoleTitle => '移除你自己的角色？';

  @override
  String get rolesRemoveOwnRoleBody => '你将成为普通成员。降级后你无法自行恢复，只有角色比你高的人才能把它调回来。';

  @override
  String get rolesLosePermissionsWarning => '你将无法再修改这个房间的角色与权限。';

  @override
  String get rolesRemoveOwnRoleConfirm => '移除我的角色';

  @override
  String get rolesPermissionsHelp => '为每项操作选择所需的最低角色。';

  @override
  String get rolesMessagesTitle => '消息与内容';

  @override
  String get rolesMembershipTitle => '成员管理';

  @override
  String get rolesDetailsTitle => '房间资料';

  @override
  String get rolesSettingsTitle => '房间设置';

  @override
  String get rolesActionSendMessages => '发送消息';

  @override
  String get rolesActionRedactOthers => '删除他人的消息';

  @override
  String get rolesActionPinMessages => '置顶消息';

  @override
  String get rolesActionNotifyRoom => '通知全体成员（@room）';

  @override
  String get rolesActionInvite => '邀请成员';

  @override
  String get rolesActionKick => '移出成员';

  @override
  String get rolesActionBan => '封禁成员';

  @override
  String get rolesActionChangeName => '修改房间名称';

  @override
  String get rolesActionChangeTopic => '修改话题';

  @override
  String get rolesActionChangeAvatar => '修改房间头像';

  @override
  String get rolesActionChangeJoinRule => '修改加入规则';

  @override
  String get rolesActionChangeHistoryVisibility => '修改历史消息可见范围';

  @override
  String get rolesActionEnableEncryption => '启用加密';

  @override
  String get rolesActionChangePowerLevels => '修改角色与权限';

  @override
  String get rolesActionChangeOtherSettings => '修改其他设置';

  @override
  String rolesCustomLevel(int level) {
    return '自定义（$level）';
  }

  @override
  String get rolesAboveOwnRole => '需要比你更高的角色';

  @override
  String rolesThresholdFailed(String permission) {
    return '无法更改“$permission”';
  }

  @override
  String get knockRequestsTitle => '加入申请';

  @override
  String get knockRequestsEmpty => '没有待处理的加入申请';

  @override
  String knockRequestsPendingCount(int count) {
    return '$count 个待处理';
  }

  @override
  String get knockRequestsAccept => '批准';

  @override
  String get knockRequestsDecline => '拒绝';

  @override
  String get knockRequestsDeclineAndBan => '拒绝并封禁';

  @override
  String knockRequestsAcceptFailed(String name) {
    return '无法批准 $name 的申请';
  }

  @override
  String knockRequestsDeclineFailed(String name) {
    return '无法拒绝 $name 的申请';
  }

  @override
  String knockRequestsBanFailed(String name) {
    return '无法拒绝并封禁 $name';
  }

  @override
  String get knockRequestsNoLongerPending => '该申请已被撤回或已被处理';

  @override
  String knockRequestsDeclineTitle(String name) {
    return '拒绝 $name 的加入申请？';
  }

  @override
  String get knockRequestsDeclineDescription => '对方之后仍可再次申请加入。';

  @override
  String knockRequestsBanTitle(String name) {
    return '拒绝并封禁 $name？';
  }

  @override
  String get knockRequestsBanDescription => '在解除封禁之前，对方既不能加入，也不能再次申请。';

  @override
  String get knockRequestsReasonHelp => '对方和房间成员都能看到';

  @override
  String knockRequestsBannerOne(String name) {
    return '$name 申请加入此房间';
  }

  @override
  String knockRequestsBannerMany(int count) {
    return '$count 人申请加入此房间';
  }

  @override
  String get knockRequestsView => '查看';

  @override
  String get knockRequestsDismiss => '关闭';

  @override
  String knockDialogTitle(String roomName) {
    return '申请加入“$roomName”';
  }

  @override
  String get knockDialogDescription => '房间成员会决定是否让你加入。在此之前，你可以随时撤回申请。';

  @override
  String get knockDialogReason => '附言（可选）';

  @override
  String get knockDialogReasonHelp => '房间成员都能看到';

  @override
  String get knockDialogSend => '发送申请';

  @override
  String get knockFailed => '无法申请加入';

  @override
  String get knockPending => '已申请，等待批准';

  @override
  String get knockAccepted => '你的申请已获批准';

  @override
  String get knockDeclined => '你的申请被拒绝了';

  @override
  String get knockBanned => '你已被此房间封禁';

  @override
  String get knockWithdraw => '撤回';

  @override
  String get knockWithdrawFailed => '无法撤回申请';

  @override
  String get knockAskAgain => '再次申请';

  @override
  String get newRoomJoinRule => '谁可以加入';

  @override
  String get roomReplacedTitle => '此房间已被替换';

  @override
  String get roomReplacedHint => '这里已无法发送消息，对话已移至新房间继续。';

  @override
  String get roomReplacedOpen => '前往新房间';

  @override
  String get roomReplacedJoinFailed => '无法加入新房间';

  @override
  String get roomLeftTitle => '你已不在此房间中';

  @override
  String get roomLeftHint => '你已退出此房间，或被移出了房间。这里已无法发送消息。';

  @override
  String get roomBannedTitle => '你已被此房间封禁';

  @override
  String get roomBannedHint => '这里已无法发送消息。';

  @override
  String get roomTileReplaced => '已被新房间替换';

  @override
  String get messageListPredecessorHint => '此房间延续自一个较早的对话。';

  @override
  String get messageListOpenPredecessor => '查看更早的消息';

  @override
  String get roomDetailsUpgrade => '升级房间';

  @override
  String roomDetailsUpgradeSubtitle(String version) {
    return '升级到服务器推荐的房间版本 $version';
  }

  @override
  String get roomUpgradeTitle => '升级此房间？';

  @override
  String roomUpgradeVersions(String current, String target) {
    return '房间版本 $current → $target';
  }

  @override
  String get roomUpgradeDescription =>
      '将创建一个新房间，并沿用此房间的名称、主题、头像、别名和权限设置；此房间随即关闭，任何人都不能再在这里发消息。成员不会被自动迁移：每个人都需要自己加入新房间，此房间会引导他们前往。历史消息留在此房间，仍可从新房间打开查看。此操作无法撤销。';

  @override
  String get roomUpgradeConfirm => '升级';

  @override
  String get roomUpgradeFailed => '无法升级房间';

  @override
  String get messageReactionNameSeparator => '、';

  @override
  String messageReactionNamesAndMore(String names, int count) {
    return '$names和另外 $count 人';
  }

  @override
  String messageReactionSendersTooltip(String names, String reaction) {
    return '$names用 $reaction 回应了';
  }

  @override
  String messageReactionChipLabel(String reaction, int count, String names) {
    return '$reaction，$count 个回应：$names';
  }

  @override
  String get messageReactionShowSenders => '显示回应的人';

  @override
  String get messageReactions => '表情回应';

  @override
  String messageReactionTab(String reaction, int count) {
    return '$reaction，$count';
  }

  @override
  String get chatRoomEditPollTitle => '编辑投票';

  @override
  String get chatRoomEditPollHasVotes => '已经有人投票，这个投票不能再编辑了。';

  @override
  String get chatRoomEditPollEnded => '这个投票已经结束，不能再编辑了。';

  @override
  String get chatRoomEditPollFailed => '编辑投票失败';

  @override
  String get chatRoomPollMaxSelections => '每人可选项数';

  @override
  String get chatRoomPollMaxSelectionsDescription => '每位投票者最多能选几项';

  @override
  String chatRoomPollMaxSelectionsValue(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '最多 $count 项',
      one: '1 项',
    );
    return '$_temp0';
  }

  @override
  String get messagePollShowVoters => '投票人';

  @override
  String messagePollChooseUpTo(int count) {
    return '最多选 $count 项';
  }

  @override
  String messagePollStatusWithChoices(String status, String choices) {
    return '$status · $choices';
  }

  @override
  String messagePollVotersTab(String answer, int count) {
    return '$answer，$count 票';
  }

  @override
  String get messagePollNoVoters => '还没有人选这一项';

  @override
  String get chatBackgroundTitle => '聊天背景';

  @override
  String get chatBackgroundNone => '无';

  @override
  String get chatBackgroundFollowAccount => '账户默认';

  @override
  String get chatBackgroundChooseImage => '选择图片';

  @override
  String get chatBackgroundImageDimming => '图片压暗';

  @override
  String get chatBackgroundImageFading => '图片淡化';

  @override
  String get chatBackgroundSolidColors => '纯色';

  @override
  String get chatBackgroundGradients => '渐变';

  @override
  String get chatBackgroundImageUnreadable => '无法将此图片用作背景';

  @override
  String chatBackgroundGradientLabel(int number) {
    return '渐变 $number';
  }

  @override
  String chatBackgroundSolidColorLabel(int number) {
    return '纯色 $number';
  }

  @override
  String get qrScannerStarting => '正在启动相机';

  @override
  String get qrScannerHint => '将相机对准二维码';

  @override
  String get qrScannerSwitchCamera => '切换相机';

  @override
  String get qrScannerScanned => '已读取二维码';

  @override
  String get qrScannerPermissionDenied => '相机权限被拒绝';

  @override
  String get qrScannerPermissionDeniedHint => '请在系统设置中允许 Meteor 使用相机，然后重试。';

  @override
  String get qrScannerOpenSettings => '打开设置';

  @override
  String get qrScannerNoCamera => '未找到相机';

  @override
  String get qrScannerNoCameraHint => '请连接相机后重试。';

  @override
  String get qrScannerBusy => '相机正被占用';

  @override
  String get qrScannerBusyHint => '其他应用或通话正在使用相机，请关闭后重试。';

  @override
  String get qrScannerUnavailable => '此处无法使用相机';

  @override
  String get qrScannerUnavailableHint => '此设备暂不支持扫描二维码。';

  @override
  String get qrScannerFailed => '相机停止工作';

  @override
  String get qrScannerFailedHint => '请重试，或换用其他相机。';

  @override
  String get qrScannerDebugTitle => '扫码器（调试）';

  @override
  String get qrScannerDebugScanAgain => '再扫一次';

  @override
  String get notificationRulesTitle => '此账户的规则';

  @override
  String get notificationRulesDescription =>
      '保存在服务器上，在你的所有设备和其他 Matrix 客户端中都生效。房间自己的设置优先。';

  @override
  String get notificationRulesDirectChats => '私聊';

  @override
  String get notificationRulesGroupChats => '群聊';

  @override
  String get notificationRulesMismatched => '加密和未加密的聊天设置不一致，点按修复';

  @override
  String get notificationRulesMismatchedDescription =>
      '加密和未加密的聊天设置不一致，可能是其他客户端改的。请为两者选择同一个设置。';

  @override
  String get notificationRulesRoomMentions => '@room';

  @override
  String get notificationRulesRoomMentionsDescription => '有人提醒整个房间时通知';

  @override
  String get notificationRulesInvites => '邀请';

  @override
  String get notificationRulesInvitesDescription => '有人邀请你加入房间时通知';

  @override
  String get notificationRulesCalls => '通话';

  @override
  String get notificationRulesCallsDescription => '有人呼叫你时通知';

  @override
  String get notificationRulesLoadFailed => '无法加载通知规则';

  @override
  String get notificationRulesSaveFailed => '无法修改通知规则';

  @override
  String get mediaPreviewShowImage => '显示图片';

  @override
  String get mediaPreviewShowVideo => '显示视频';

  @override
  String get mediaPreviewHidden => '媒体已隐藏';

  @override
  String get mediaPreviewSettingsTitle => '媒体预览';

  @override
  String get mediaPreviewShowGroup => '显示图片和视频';

  @override
  String get mediaPreviewAlways => '总是显示';

  @override
  String get mediaPreviewAlwaysHelp => '在所有房间中';

  @override
  String get mediaPreviewPrivate => '仅在私密房间显示';

  @override
  String get mediaPreviewPrivateHelp => '私聊和需要邀请或申请才能加入的房间。其他房间中点按才显示。';

  @override
  String get mediaPreviewNever => '从不显示';

  @override
  String get mediaPreviewNeverHelp => '点按图片或视频才显示。';

  @override
  String get mediaPreviewOwnNote =>
      '你自己发送的图片和视频总是显示。这些设置保存在你的账号中，你登录的其他应用也会遵循。';

  @override
  String get mediaPreviewInvitesGroup => '邀请';

  @override
  String get mediaPreviewHideInviteAvatars => '隐藏邀请中的头像';

  @override
  String get mediaPreviewHideInviteAvatarsHelp => '不显示邀请你的房间和用户的头像';

  @override
  String get mediaPreviewSaveFailed => '无法更改媒体预览设置';

  @override
  String get mediaPreviewLoadFailed => '无法加载媒体预览设置';

  @override
  String get roomPreviewRecentMessages => '最近的消息';

  @override
  String get roomPreviewJoinToTakePart => '加入房间后才能参与聊天。';

  @override
  String invitePreviewInvitedBy(String name) {
    return '$name 邀请了你';
  }

  @override
  String get settingsDeveloperOptions => '开发者选项';

  @override
  String get settingsDeveloperOptionsSwitch => '使用开发者选项';

  @override
  String get settingsDeveloperOptionsSwitchDescription =>
      '关闭后，下面的选项也会关闭，设置里不再显示此页';

  @override
  String get messageActionViewSource => '查看事件源';

  @override
  String get eventSourceTitle => '事件源';

  @override
  String get eventSourceEventId => '事件 ID';

  @override
  String get eventSourceRoomId => '房间 ID';

  @override
  String get eventSourceSender => '发送者';

  @override
  String get eventSourceTime => '时间';

  @override
  String get eventSourceEvent => '事件';

  @override
  String get eventSourceEncrypted => '加密事件';

  @override
  String get eventSourceDecrypted => '解密后的事件';

  @override
  String get eventSourceNotDecrypted => '未能解密';

  @override
  String get eventSourceCopyJson => '复制 JSON';

  @override
  String get eventSourceCopyEventId => '复制事件 ID';

  @override
  String get eventSourceJsonCopied => 'JSON 已复制';

  @override
  String get eventSourceEventIdCopied => '事件 ID 已复制';

  @override
  String get eventSourceLoadFailed => '无法加载事件';

  @override
  String get eventSourceMissingKey => '这台设备没有这条消息的密钥。';

  @override
  String eventSourceMissingKeyOfSession(String sessionId) {
    return '这台设备没有这条消息所在会话 $sessionId 的密钥。';
  }

  @override
  String eventSourceWithheld(String code) {
    return '发送者的设备拒绝提供密钥（$code）。';
  }

  @override
  String get eventSourceUnknownMessageIndex => '这台设备上的密钥只能解开这个会话里更晚的消息。';

  @override
  String get eventSourceMalformedEvent => '加密事件的格式不正确。';

  @override
  String get eventSourceDecryptionFailed => '这台设备上的密钥解不开这条消息。';

  @override
  String get eventSourceInvalidPayload => '解密后的内容不是有效的事件。';

  @override
  String get eventSourceMismatchedIdentityKeys => '密钥来自的设备与它声称的发送设备不符。';

  @override
  String get eventSourceSenderNotTrusted => '发送者的可信程度不足，因此没有解密这条消息。';

  @override
  String get eventSourceRedacted => '消息已被删除，密文也随之移除。';

  @override
  String get eventSourceUnknownFailure => '解密失败，原因未知。';

  @override
  String get shareTitle => '分享到';

  @override
  String get shareSearchHint => '搜索聊天';

  @override
  String get shareRecentChats => '最近的聊天';

  @override
  String get shareSearchResults => '搜索结果';

  @override
  String get shareNoChats => '没有可以发送的聊天';

  @override
  String get shareNoMatchingChats => '没有匹配的聊天';

  @override
  String get shareDirectChat => '私聊';

  @override
  String shareMemberCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 位成员',
    );
    return '$_temp0';
  }

  @override
  String shareFileCount(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '$count 个文件',
    );
    return '$_temp0';
  }

  @override
  String shareUnreadableFiles(int count) {
    String _temp0 = intl.Intl.pluralLogic(
      count,
      locale: localeName,
      other: '有 $count 个文件无法读取',
    );
    return '$_temp0';
  }

  @override
  String get sharePreparing => '正在准备…';

  @override
  String get shareNothingToSend => '分享的内容无法发送';

  @override
  String get shareSignInNotice => '登录后即可发送分享到 Meteor 的内容，在此之前会一直保留。';

  @override
  String get shareDiscard => '放弃';

  @override
  String get shareMessageHint => '消息';

  @override
  String get shareSendFailed => '发送失败';

  @override
  String get shareNeedsSignInTitle => '尚未登录';

  @override
  String get shareNeedsSignIn => '请先在 Meteor 中登录，然后再分享。';

  @override
  String get shareLoadingChats => '正在加载聊天…';

  @override
  String get shareChatsUnavailable => '无法加载聊天';

  @override
  String shareSendingTo(String name) {
    return '正在发送到 $name';
  }

  @override
  String shareSendingCount(int current, int total) {
    return '第 $current 条，共 $total 条';
  }

  @override
  String get shareCancelling => '正在取消';

  @override
  String get shareCancelledTitle => '已取消发送';

  @override
  String get shareItemSent => '已发出';

  @override
  String get shareItemNotSent => '未发出';

  @override
  String shareSentSoFar(int sent, int total) {
    return '已发出 $sent 条，共 $total 条。已发出的会留在聊天里。';
  }

  @override
  String get callShareScreen => '共享屏幕';

  @override
  String get callStopScreenShare => '停止共享';

  @override
  String get callSharingScreen => '正在共享屏幕';

  @override
  String get callScreenShareFailed => '无法共享屏幕。';

  @override
  String get callScreenShareDenied => 'Meteor 没有录制屏幕的权限，无法共享屏幕。';

  @override
  String get callOpenScreenRecordingSettings => '打开系统设置';

  @override
  String callScreenShareOf(String name) {
    return '$name 的屏幕';
  }

  @override
  String get callTileScreenShare => '共享的屏幕';

  @override
  String get callShowEveryone => '显示所有人';

  @override
  String get callShowScreenShare => '显示共享的屏幕';

  @override
  String get callScreenSharePickerTitle => '共享屏幕';

  @override
  String get callScreenShareScreens => '屏幕';

  @override
  String get callScreenShareWindows => '窗口';

  @override
  String callScreenShareScreen(int number) {
    return '屏幕 $number';
  }

  @override
  String get callScreenShareNoSources => '没有可以共享的屏幕或窗口。';

  @override
  String get callScreenShareSourcesFailed => '无法列出屏幕和窗口。';

  @override
  String get qrLoginSignInEntry => '用二维码登录';

  @override
  String get qrLoginLetInEntry => '登录其他设备';

  @override
  String get qrLoginLetInEntrySubtitle => '通过二维码用这台设备登录新设备';

  @override
  String get qrLoginScanSignedInDevice => '在已登录的设备上选择“登录其他设备”，然后扫描它显示的二维码。';

  @override
  String get qrLoginScanNewDevice => '在新设备上选择“用二维码登录”，然后扫描它显示的二维码。';

  @override
  String get qrLoginShowToSignedInDevice => '在已登录的设备上选择“登录其他设备”，然后扫描此二维码。';

  @override
  String get qrLoginShowToNewDevice => '用要登录的设备扫描此二维码。';

  @override
  String get qrLoginQrCodeLabel => '登录二维码';

  @override
  String get qrLoginShowInstead => '改为显示二维码';

  @override
  String get qrLoginScanInstead => '改为扫描二维码';

  @override
  String get qrLoginNotALoginCode => '这不是用于登录的二维码。';

  @override
  String get qrLoginCodeOfNewDevice => '这是另一台待登录设备的二维码。请扫描已登录设备显示的二维码。';

  @override
  String get qrLoginCodeOfSignedInDevice => '这是已登录设备的二维码。请扫描新设备显示的二维码。';

  @override
  String get qrLoginConnecting => '正在连接…';

  @override
  String get qrLoginEnterCheckCode => '输入另一台设备上显示的两位校验码。';

  @override
  String get qrLoginCheckCodeLabel => '校验码';

  @override
  String get qrLoginCheckCodeHint => '另一台设备询问时，在那里输入。';

  @override
  String get qrLoginUserCodeLabel => '确认码';

  @override
  String get qrLoginUserCodeHint =>
      '另一台设备会打开你的账号页面。页面要求输入代码时，输入此码；页面显示代码时，只有与此码相同才批准。';

  @override
  String get qrLoginWaitingForOtherDevice => '正在等待另一台设备…';

  @override
  String get qrLoginApproveOnAccountPage =>
      '在你的账号页面上批准新设备。页面要求输入代码时，输入新设备显示的确认码；页面显示代码时，确认它与新设备显示的一致。';

  @override
  String get qrLoginOpenAccountPageAgain => '重新打开页面';

  @override
  String get qrLoginSigningIn => '正在登录…';

  @override
  String get qrLoginSettingUpNewDevice => '正在设置新设备…';

  @override
  String get qrLoginSignedInTitle => '已登录';

  @override
  String get qrLoginLetInDoneTitle => '新设备已登录';

  @override
  String get qrLoginLetInDoneMessage => '它已通过验证，可以读取你的加密消息。';

  @override
  String get qrLoginFailedTitle => '无法用二维码登录';

  @override
  String get qrLoginCancelled => '登录已取消。';

  @override
  String get qrLoginOtherDeviceCancelled => '另一台设备取消了登录。';

  @override
  String get qrLoginDeclined => '新设备未获批准。';

  @override
  String get qrLoginExpired => '登录用时过长，已过期。';

  @override
  String get qrLoginInsecure => '无法确保两台设备之间的连接安全。请确认没有其他人能看到二维码，然后重试。';

  @override
  String get qrLoginWrongCheckCode => '校验码不匹配。';

  @override
  String get qrLoginUnsupported => '服务器或另一台设备不支持这种登录方式。';

  @override
  String get qrLoginDeviceAlreadyExists => '新设备已经登录。';

  @override
  String get qrLoginDeviceNotFound => '你的账号中没有出现新设备。';

  @override
  String get qrLoginCannotOpenAccountPage => '无法打开你的账号页面。';

  @override
  String get qrLoginNotVerified => '这台设备尚未验证，无法转交你的加密密钥。请先验证它。';

  @override
  String get qrLoginOtherDeviceFailed => '另一台设备出了问题。';

  @override
  String get appLockTitle => '应用锁';

  @override
  String get appLockEnable => '用 PIN 锁定 Meteor';

  @override
  String appLockEnableDescription(int minutes) {
    String _temp0 = intl.Intl.pluralLogic(
      minutes,
      locale: localeName,
      other: '打开 Meteor 时，以及在后台超过 $minutes 分钟后，需要输入 PIN。',
    );
    return '$_temp0';
  }

  @override
  String get appLockChangePin => '更改 PIN';

  @override
  String get appLockSetPin => '设置 PIN';

  @override
  String appLockUnlockWith(String method) {
    return '使用$method解锁';
  }

  @override
  String get appLockBiometrics => '指纹或面容';

  @override
  String appLockAttemptsNote(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other: '连续输错 $attempts 次 PIN 后，Meteor 会退出此设备上的所有账号。',
    );
    return '$_temp0锁定期间同步和通知照常。';
  }

  @override
  String get appLockDisableTitle => '关闭应用锁？';

  @override
  String get appLockDisableMessage => '打开 Meteor 时将不再需要输入 PIN。';

  @override
  String get appLockDisableConfirm => '关闭';

  @override
  String get appLockDisable => '关闭应用锁';

  @override
  String get appLockEnterCurrentPin => '输入当前 PIN';

  @override
  String get appLockSaveFailed => '无法保存应用锁。';

  @override
  String appLockBiometricsFailed(String method) {
    return '$method未能确认是你本人。';
  }

  @override
  String appLockChoosePin(int digits) {
    String _temp0 = intl.Intl.pluralLogic(
      digits,
      locale: localeName,
      other: '设置 $digits 位 PIN',
    );
    return '$_temp0';
  }

  @override
  String get appLockConfirmPin => '再次输入 PIN';

  @override
  String get appLockPinMismatch => '两次输入的 PIN 不一致，请重新设置。';

  @override
  String get appLockPinTooEasy => '这个 PIN 太容易被猜到，请换一个。';

  @override
  String get appLockEnterPin => '输入 PIN';

  @override
  String appLockWrongPin(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other: 'PIN 错误，还可以尝试 $attempts 次。',
    );
    return '$_temp0';
  }

  @override
  String appLockAttemptsLeft(int attempts) {
    String _temp0 = intl.Intl.pluralLogic(
      attempts,
      locale: localeName,
      other: '还可以尝试 $attempts 次。',
    );
    return '$_temp0';
  }

  @override
  String appLockPinProgress(int entered, int digits) {
    return '已输入 $entered 位，共 $digits 位';
  }

  @override
  String get appLockDeleteDigit => '删除一位';

  @override
  String get appLockForgotPin => '忘记 PIN？';

  @override
  String get appLockForgotPinMessage =>
      '不输入 PIN 就只能退出此设备上的所有账号才能打开 Meteor。重新登录后可以设置新的 PIN。';

  @override
  String get appLockSignOut => '退出登录';

  @override
  String get appLockSigningOut => '正在退出所有账号…';

  @override
  String get appLockSignOutFailed => '退出登录未完成。';

  @override
  String get appLockSignOutRetry => '重试';

  @override
  String get appLockOpenApp => 'PIN 输错次数过多。请打开 Meteor 继续。';

  @override
  String get appLockOpenAppToSignOut => '退出登录未完成。请打开 Meteor 继续。';

  @override
  String get appLockStorageNotWritable => '无法写入设备存储，因此没有验证 PIN。请腾出存储空间后再试。';

  @override
  String get appLockUnlockReason => '解锁 Meteor';

  @override
  String deletedMessagesRun(int count) {
    return '已删除 $count 条消息';
  }

  @override
  String deletedMessagesRunBy(int count, String name) {
    return '$name 删除了 $count 条消息';
  }

  @override
  String deletedMessagesRunByYou(int count) {
    return '你删除了 $count 条消息';
  }

  @override
  String get roomListCalls => '通话';

  @override
  String get callsSearchHint => '搜索通话记录';

  @override
  String get callsFilterAll => '全部';

  @override
  String get callsFilterMissed => '未接';

  @override
  String get callsOngoing => '正在进行';

  @override
  String callsOngoingKind(String kind, int count) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频通话',
      'other': '语音通话',
    });
    return '$_temp0 · $count 人';
  }

  @override
  String get callsJoin => '加入';

  @override
  String callsIncoming(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频来电',
      'other': '语音来电',
    });
    return '$_temp0';
  }

  @override
  String callsOutgoing(String kind) {
    String _temp0 = intl.Intl.selectLogic(kind, {
      'video': '视频去电',
      'other': '语音去电',
    });
    return '$_temp0';
  }

  @override
  String callsPeople(int count) {
    return '$count 人';
  }

  @override
  String callsMergedCount(int count) {
    return '（$count）';
  }

  @override
  String get callsCallBack => '回拨';

  @override
  String get callsCallBackVoice => '回拨（语音）';

  @override
  String get callsCallBackVideo => '回拨（视频）';

  @override
  String get callsOpenRoom => '打开房间';

  @override
  String get callsRemove => '从记录中移除';

  @override
  String get callsEmptyTitle => '还没有通话记录';

  @override
  String get callsEmptyBody => '你的来电、去电和未接来电会显示在这里。在这台设备上登录之前的通话不会显示。';

  @override
  String get callsNoMissed => '没有未接来电';

  @override
  String get callsNoMatches => '没有匹配的通话';

  @override
  String get callsLoadFailed => '无法读取通话记录';

  @override
  String get callsStartCall => '发起通话';

  @override
  String get startCallSearchHint => '搜索联系人或群组';

  @override
  String get startCallPrompt => '选择要呼叫的人，或选择一个群组发起群组通话。';

  @override
  String get startCallChats => '聊天';

  @override
  String get startCallPeople => '联系人';

  @override
  String get startCallVoice => '语音通话';

  @override
  String get startCallVideo => '视频通话';

  @override
  String get startCallFailed => '无法发起通话';
}
