// ignore: unused_import
import 'package:intl/intl.dart' as intl;

import 'app_localizations.dart';

// ignore_for_file: type=lint

/// The translations for English (`en`).
class AppLocalizationsEn extends AppLocalizations {
  AppLocalizationsEn([String locale = 'en']) : super(locale);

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
