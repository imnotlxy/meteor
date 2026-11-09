import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';

import 'package:file_selector/file_selector.dart' as file_selector;
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/chat_background_page.dart';
import 'package:meteor/pages/chat_room/composer_key_handler.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/pages/chat_room/composer_completion.dart';
import 'package:meteor/pages/chat_room/emoji_completion.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/chat_room/history_pagination_backoff.dart';
import 'package:meteor/pages/chat_room/history_slots.dart';
import 'package:meteor/pages/chat_room/identity_warning_banner.dart';
import 'package:meteor/pages/chat_room/image_mosaic.dart';
import 'package:meteor/pages/chat_room/key_download_banner.dart';
import 'package:meteor/pages/chat_room/mention_suggestion.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/room_left_banner.dart';
import 'package:meteor/pages/chat_room/room_replaced_banner.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/pages/knock_requests/knock_requests_banner.dart';
import 'package:meteor/pages/forward_message_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/settings_page.dart';
import 'package:meteor/pages/thread_list_page.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/attachments/file_transfer.dart';
import 'package:meteor/services/attachments/image_size.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/attachments/voice_recording_merge.dart';
import 'package:meteor/services/cancellation.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/message_quote.dart';
import 'package:meteor/services/formatting/shortcodes.dart';
import 'package:meteor/services/formatting/slash_commands.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/media_autoplay.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/own_membership.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/trackpad.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/services/typing_notice_sender.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/theme/app_theme.dart';
import 'package:meteor/theme/content_colors.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/anchored_overlay_layout.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/attachment_drop_region.dart';
import 'package:meteor/widgets/attachment_paste_actions.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/inline_looping_video.dart';
import 'package:meteor/widgets/menu_icon_button.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/report_message_dialog.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/widgets/viewport_visibility.dart';
import 'package:meteor/widgets/min_tap_target.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/widgets/playback_problem_view.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/widgets/route_on_top.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/widgets/transfers_button.dart';
import 'package:meteor/widgets/user_presence.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor_media/meteor_media.dart';
import 'package:meteor_speech/meteor_speech.dart';

part 'chat_room_header.dart';
part 'message_list.dart';
part 'message_list_items.dart';
part 'message_deletion_dissolve.dart';
part 'history_viewport.dart';
part 'history_extent_estimator.dart';
part 'message_bubble.dart';
part 'message_large_emoji.dart';
part 'message_reactions.dart';
part 'message_reaction_senders.dart';
part 'message_bubble_footer.dart';
part 'message_edit_history.dart';
part 'message_read_receipts.dart';
part 'message_reply_preview.dart';
part 'message_send_state.dart';
part 'message_poll.dart';
part 'message_call.dart';
part 'message_media.dart';
part 'message_audio.dart';
part 'image_gallery.dart';
part 'image_editor.dart';
part 'message_audio_repository.dart';
part 'message_file.dart';
part 'attachment_send_sheet.dart';
part 'message_audio_transcription.dart';
part 'voice_playback_bar.dart';
part 'message_text.dart';
part 'message_document.dart';
part 'message_markup.dart';
part 'message_selection.dart';
part 'jump_highlight.dart';
part 'message_spoiler.dart';
part 'compose_bar.dart';
part 'compose_voice_recording.dart';
part 'image_pack_picker.dart';
part 'thread_summary.dart';
part 'pinned_messages_banner.dart';
part 'pinned_messages_page.dart';
part 'room_media_page.dart';
part 'timeline_pagination.dart';
part 'chat_room_timeline.dart';
part 'chat_room_reading_position.dart';
part 'chat_room_jumps.dart';
part 'chat_room_composer.dart';
part 'chat_room_voice_recording.dart';
part 'chat_room_attachments.dart';
part 'chat_room_message_actions.dart';
part 'chat_room_message_menu.dart';
part 'chat_room_message_keys.dart';

/// Forgets the media, previews and per-room state the chat room keeps across
/// visits, so none of it outlives the account it was loaded for.
void clearChatRoomCaches() {
  _MessageAudioPlaybackController.instance.forgetSession();
  _MessageAudioRepository.instance.clear();
  _MessageAudioTranscriptionRepository.instance.clear();
  _SpoilerReveals.instance.clear();
  _ExpandedDetails.instance.clear();
  _ImagePackStore.instance.clear();
  _ThreadLatestReply.clearCache();
  _ReadingPositions.clear();
  _ChatRoomJumps._forgetJumpToDateSupport();
}

TextStyle _scaledChatTextStyle(TextStyle style, double fontScale) {
  final fontSize = style.fontSize;
  if (fontSize == null || (fontScale - 1).abs() < 0.005) {
    return style;
  }
  return style.copyWith(fontSize: fontSize * fontScale);
}

TextStyle? _scaledChatTextStyleOrNull(TextStyle? style, double fontScale) {
  if (style == null) {
    return null;
  }
  return _scaledChatTextStyle(style, fontScale);
}

class _ReadReceiptUser {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  /// Set when the reader is the only other member of the room, the one case
  /// where the indicator tells when the message was read.
  final bool isSoleOtherMember;

  /// When their receipt says they read it; null if the receipt has no time.
  final DateTime? readAt;

  const _ReadReceiptUser({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
    this.isSoleOtherMember = false,
    this.readAt,
  });
}

/// A pure chat content widget that displays messages and a compose bar.
///
/// This widget can be embedded in a two-pane layout or presented as a standalone
/// route on narrow screens. When used as a standalone route, the parent can
/// provide [onBack] and [onEnterTwoPane] callbacks to coordinate responsive
/// navigation.
///
/// With [threadRootEventId] set it shows that thread instead of the room's
/// main timeline. The room page opens threads in a side pane when it is wide
/// enough, and as a pushed page otherwise.
///
/// Jumping to a message (a reply quote, a pinned message, a search result)
/// that is not loaded swaps the live timeline for a focused one loaded around
/// it, until the user goes back to the latest messages.
class ChatRoomPage extends StatefulWidget {
  final String roomId;
  final String roomName;
  final String? threadRootEventId;

  /// A message to show, highlighted, as soon as the page opens.
  final String? initialJumpEventId;

  @visibleForTesting
  final ChatTimelineFactory timelineFactory;

  @visibleForTesting
  final MediaPicker mediaPicker;

  @visibleForTesting
  final VideoMetadataRead readVideoMetadata;

  /// The other member of a direct chat; the header shows their presence.
  final String? directUserId;

  /// Shown under a group chat's name, as known when the page opened; sync
  /// keeps it current afterwards.
  final int? joinedMembersCount;

  /// The room that replaced this one, as known when the page opened; sync
  /// keeps it current afterwards.
  final RoomSuccessor? successor;

  /// The room this one replaced, as known when the page opened.
  final RoomPredecessor? predecessor;

  /// The user's unread mentions in the room, as counted when the page
  /// opened; sync keeps it current afterwards.
  final int unreadMentionsCount;
  final VoidCallback? onBack;
  final IconData backIcon;
  final VoidCallback? onEnterTwoPane;
  final LeaveRoomCallback? onLeaveRoom;
  final bool isLeaveRoomPending;
  final bool focusComposerOnOpen;

  /// Set on a thread shown next to its room's main timeline.
  final bool isBesideRoomTimeline;

  const ChatRoomPage({
    super.key,
    required this.roomId,
    required this.roomName,
    this.threadRootEventId,
    this.initialJumpEventId,
    this.timelineFactory = NativeTimeline.new,
    this.mediaPicker = const SystemMediaPicker(),
    this.readVideoMetadata = VideoMetadataReader.read,
    this.directUserId,
    this.joinedMembersCount,
    this.successor,
    this.predecessor,
    this.unreadMentionsCount = 0,
    this.onBack,
    this.backIcon = Icons.arrow_back,
    this.onEnterTwoPane,
    this.onLeaveRoom,
    this.isLeaveRoomPending = false,
    this.focusComposerOnOpen = false,
    this.isBesideRoomTimeline = false,
  });

  @override
  State<ChatRoomPage> createState() => _ChatRoomPageState();
}

/// Leaves the room, asking first unless the user already [confirmed] it
/// elsewhere, e.g. in the report dialog.
typedef LeaveRoomCallback = void Function({bool confirmed});

/// Creates the timelines a [ChatRoomPage] shows; tests substitute fakes.
typedef ChatTimelineFactory = ChatTimelineSource Function(
  String roomId, {
  String? threadRootEventId,
  String? focusedEventId,
});

/// A message to scroll to once it shows up in the list.
class _PendingJump {
  final String? eventId;
  final String? messageId;

  /// Off right after swapping timelines, where there is no position to
  /// animate from.
  final bool animate;

  /// Set to put the viewport back there instead of showing the message.
  final _ReadingPosition? restoring;

  /// Places the message at the top of the viewport, unhighlighted, instead
  /// of showing it off.
  final bool isUnreadStart;

  /// Set to show the first message sent at or after this time instead of a
  /// given one.
  final DateTime? since;

  /// Set to put the message's row back where it was before a jump away
  /// from it: this far above the viewport's bottom edge.
  final double? returnOffset;

  const _PendingJump.event(String this.eventId, {this.animate = true})
    : messageId = null,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.message(String this.messageId)
    : eventId = null,
      animate = true,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.unreadStart(String this.messageId)
    : eventId = null,
      animate = false,
      restoring = null,
      isUnreadStart = true,
      since = null,
      returnOffset = null;

  _PendingJump.restore(_ReadingPosition this.restoring)
    : eventId = null,
      messageId = restoring.messageId,
      animate = false,
      isUnreadStart = false,
      since = null,
      returnOffset = null;

  const _PendingJump.since(DateTime this.since)
    : eventId = null,
      animate = true,
      messageId = null,
      restoring = null,
      isUnreadStart = false,
      returnOffset = null;

  /// Back to [point], by its event where it has one, as another timeline
  /// gives the same event another message id.
  _PendingJump.returnTo(_ReturnPoint point)
    : eventId = point.eventId,
      messageId = point.messageId,
      animate = false,
      restoring = null,
      isUnreadStart = false,
      since = null,
      returnOffset = point.pixelsAboveRow;

  bool matches(ChatMessage message) {
    if (since case final since?) {
      return !message.timestamp.isBefore(since);
    }
    return eventId != null
        ? message.eventId == eventId
        : message.id == messageId;
  }
}

/// Where the viewport was before a jump away from it, which the
/// button above the jump-to-bottom one leads back to.
class _ReturnPoint {
  final String messageId;
  final String? eventId;

  /// See [_ReadingPosition.pixelsAboveRow].
  final double pixelsAboveRow;

  const _ReturnPoint({
    required this.messageId,
    required this.eventId,
    required this.pixelsAboveRow,
  });
}

/// A focused timeline already opened around [eventId].
class _PreparedFocus {
  final String eventId;
  final ChatTimelineSource timeline;
  final FocusedTimelineOpening opening;

  const _PreparedFocus(this.eventId, this.timeline, this.opening);
}

/// What the room list's shortcuts ask of the open chat room while focus is
/// outside of it, e.g. in the room list's search field.
abstract interface class ChatRoomShortcutTarget {
  void focusComposer();

  void searchMessages();

  /// Replies to the message above or below the one replied to, moving focus
  /// to the composer.
  void replyToAdjacentMessage({required bool older});
}

/// What a link to an event asks of the room's open page.
abstract interface class ChatRoomLinkTarget {
  /// Scrolls to the event, loading it first when it is not loaded.
  void showEvent(String eventId);
}

class _ChatRoomPageState extends State<ChatRoomPage>
    with
        _ChatRoomMessageMenu,
        _ChatRoomVoiceRecording,
        _ChatRoomComposer,
        _ChatRoomAttachments,
        _ChatRoomMessageActions,
        _ChatRoomTimelineView,
        _ChatRoomJumps,
        _ChatRoomReadingPosition,
        _ChatRoomMessageKeys
    implements ChatRoomShortcutTarget, ChatRoomLinkTarget {
  static const double _threadSidePaneMinRoomWidth = 820;

  late final StreamSubscription<RoomKeyDownload> _keyDownloadSubscription;
  late final StreamSubscription<PinnedMessages> _pinnedMessagesSubscription;
  late final StreamSubscription<SyncStatus> _syncStatusSubscription;

  late final StreamSubscription<TypingUsers> _typingUsersSubscription;
  late final StreamSubscription<String> _roomStateSubscription;
  late StreamSubscription<RoomSummary> _roomUpdatesSubscription;
  late final OwnMembershipNotifier _ownMembership;

  /// The room's name as sync last reported it, which may be newer than the
  /// one this page was opened with.
  String? _syncedRoomName;

  @override
  String get _roomName => _syncedRoomName ?? widget.roomName;

  /// The room's latest summary from sync, once one arrived.
  RoomSummary? _syncedRoom;

  int? get _joinedMembersCount =>
      _syncedRoom?.joinedMembersCount ?? widget.joinedMembersCount;

  RoomSuccessor? get _successor =>
      _syncedRoom == null ? widget.successor : _syncedRoom!.successor;

  RoomPredecessor? get _predecessor =>
      _syncedRoom == null ? widget.predecessor : _syncedRoom!.predecessor;

  bool get _isReplaced => _successor != null;

  /// The user's own membership once it no longer lets them take part.
  SpaceRoomMembership? get _lostMembership =>
      _ownMembership.allowsTakingPart ? null : _ownMembership.value;

  /// Nothing can be sent to a room that was replaced or that the user is no
  /// longer in.
  @override
  bool get _isClosedToSending => _isReplaced || _lostMembership != null;

  /// Leaving is only offered while the user is in the room.
  LeaveRoomCallback? get _onLeaveRoom =>
      _ownMembership.allowsTakingPart ? widget.onLeaveRoom : null;
  List<String> _typingUsers = const [];
  bool _hasTypingUsersUpdate = false;
  @override
  late TypingNoticeSender _typingNotices;

  /// The latest incomplete key backup download, or `null` once dismissed.
  RoomKeyDownload? _keyDownload;
  bool _isRetryingDecryption = false;

  bool _hasHandledTwoPaneTransition = false;

  String? _sidePaneThreadRootEventId;
  GlobalKey? _sidePaneThreadKey;
  String? _sidePaneThreadJumpEventId;
  bool _focusSidePaneThreadComposer = false;
  final GlobalKey _roomContentKey = GlobalKey();

  @override
  @override
  bool get _isThread => widget.threadRootEventId != null;

  late final _MessageRowActions _messageRowActions = _PageMessageRowActions(
    this,
  );

  /// Captured once, as tests replace the controller between pages.
  final _MessageAudioPlaybackController _voicePlayback =
      _MessageAudioPlaybackController.instance;
  late final _VoiceQueueSource _voiceQueue = _VoiceQueueSource(
    roomId: widget.roomId,
    threadRootEventId: widget.threadRootEventId,
    readRoomName: () => _roomName,
    readMessages: () => _timelineMessages,
    readTimeline: () => _timeline,
  );

  int _roomMembersRevision = 0;
  int _readReceiptsMessageRevision = -1;
  int _readReceiptsMembersRevision = -1;
  int? _readReceiptsJoinedMembersCount;
  Map<String, List<_ReadReceiptUser>> _cachedReadReceiptsByMessageId = const {};

  @override
  List<RoomMember> _roomMembers = [];
  Future<void>? _roomMembersLoad;

  /// Who reacted is named from these, not [_roomMembers], whose full load
  /// is slow in big rooms.
  late final RoomMemberProfileStore _memberProfiles =
      RoomMemberProfileStore.acquire(widget.roomId);

  /// Bumped after every snapshot that changed [_messages], for what follows
  /// one message outside the list, like the open list of who reacted.
  @override
  final ValueNotifier<int> _timelineChanges = ValueNotifier(0);
  @override
  bool _roomMembersLoaded = false;

  /// Set when sync changed the room's state after [_roomMembers] were
  /// loaded, so the next request for them loads them again.
  bool _roomMembersStale = false;

  @override
  bool _canNotifyRoom = false;

  @override
  void initState() {
    super.initState();
    _voicePlayback.attachQueue(_voiceQueue);
    _textController.addListener(_onTextChanged);
    EmojiPreferences.instance.recentEmoji.addListener(_refreshEmojiSuggestions);
    _scrollController.addListener(_onScroll);
    _inputFocusNode = FocusNode(
      onKeyEvent: ComposerKeyHandler(
        controller: _textController,
        onSend: _submitComposeAction,
        onFormatAction: (action) => unawaited(_applyFormatAction(action)),
        onCancel: _cancelReplyOrEdit,
        enterAction: (event) => messageEnterActionIn(context, event),
        onUndo: _undoShortcodeConversion,
        suggestions: ComposerSuggestionKeys(
          isShown: () => _showsComposerSuggestions,
          onMoveHighlight: _moveSuggestionHighlight,
          onPickHighlighted: _pickHighlightedSuggestion,
          onDismiss: _dismissComposerSuggestions,
        ),
        onEditLastMessage: _editLastOwnMessage,
      ).handle,
    );
    _inputFocusNode.addListener(_prepareEmojiCompletion);
    _selection.addListener(_handleSelectionChanged);
    HardwareKeyboard.instance.addHandler(_handleSelectionEscape);
    _keyDownloadSubscription = HubEvents.roomKeyDownload.listen(
      _onRoomKeyDownload,
    );
    _pinnedMessagesSubscription = HubEvents.pinnedMessages.listen((pinned) {
      if (mounted && !_isThread && pinned.roomId == widget.roomId) {
        _applyPinnedMessages(pinned);
      }
    });
    _syncStatusSubscription = HubEvents.syncState.listen(_onSyncStatus);
    _imagePackChanges = HubEvents.imagePacksChanged.listen(_reloadImagePacks);
    _typingUsersSubscription = HubEvents.typingUsers.listen((typing) {
      if (mounted && !_isThread && typing.roomId == widget.roomId) {
        _hasTypingUsersUpdate = true;
        setState(() => _typingUsers = typing.displayNames);
      }
    });
    _roomStateSubscription = HubEvents.roomDetailsChanged.listen(
      _onRoomStateChanged,
    );
    _listenToRoomUpdates();
    _ownMembership = OwnMembershipNotifier(widget.roomId)
      ..addListener(_onOwnMembershipChanged);
    _typingNotices = TypingNoticeSender(widget.roomId);
    unawaited(_loadTypingUsers());
    _drafts = _attachDrafts();
    _initReadingStart();
    _attachTimeline();
    _initJumps();
    if (widget.initialJumpEventId case final eventId?) {
      _jumpToEvent(eventId);
    }
    if (widget.focusComposerOnOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _inputFocusNode.requestFocus();
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _typingNotices.isEnabled =
        AppSettingsScope.maybeOf(context)?.sendTypingNotifications ?? true;
    final showDeletedMessages =
        AppSettingsScope.maybeOf(context)?.showDeletedMessages ?? true;
    _animateMessageDeletion =
        AppSettingsScope.maybeOf(context)?.animateMessageDeletion ?? true;
    if (showDeletedMessages != _showDeletedMessages) {
      _showDeletedMessages = showDeletedMessages;
      // Not applied right away: it notifies the selection's listeners, which
      // must not rebuild while this page is building.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        // A timeline still loading is filtered once its messages arrive.
        if (mounted && !_isLoading) {
          _applyMessagesSnapshot(_timelineMessages);
        }
      });
    }
    // Showing a draft may resolve its target with localized text.
    if (!_hasShownInitialDraft) {
      _hasShownInitialDraft = true;
      _showDrafts();
    }
  }

  void _listenToRoomUpdates() {
    _roomUpdatesSubscription = HubEvents.roomUpdates(widget.roomId)
        .listen((room) {
          if (!mounted) {
            return;
          }
          _onUnreadMentionCount(room.unreadMentionsCount);
          final versionsChanged =
              room.successor != _successor || room.predecessor != _predecessor;
          if (room.name != _roomName ||
              room.joinedMembersCount != _joinedMembersCount ||
              versionsChanged) {
            setState(() {
              _syncedRoomName = room.name;
              _syncedRoom = room;
            });
          } else {
            _syncedRoom = room;
          }
        });
  }

  void _onOwnMembershipChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant ChatRoomPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomName != widget.roomName) {
      _syncedRoomName = null;
    }
    assert(
      oldWidget.roomId == widget.roomId &&
          oldWidget.threadRootEventId == widget.threadRootEventId,
      'A ChatRoomPage is keyed per room and thread, so another room or '
      'thread gets a new State.',
    );
  }

  @override
  void dispose() {
    _resumeListener.dispose();
    _memberProfiles.release();
    _timelineChanges.dispose();
    final isTimelineKeptOpen = _voicePlayback.detachQueue(_voiceQueue);
    _detachDrafts();
    _detachTimeline(keepShownOpen: isTimelineKeptOpen);
    _discardDissolves();
    _preparedSearchFocus?.timeline.dispose();
    _preparedSearchFocus = null;
    HardwareKeyboard.instance.removeHandler(_handleSelectionEscape);
    _selection.dispose();
    _keyDownloadSubscription.cancel();
    _pinnedMessagesSubscription.cancel();
    _syncStatusSubscription.cancel();
    unawaited(_imagePackChanges.cancel());
    _typingUsersSubscription.cancel();
    unawaited(_roomStateSubscription.cancel());
    unawaited(_roomUpdatesSubscription.cancel());
    _ownMembership.dispose();
    _typingNotices.stop();
    _pagination.dispose();
    _disposeVoiceRecording();
    EmojiPreferences.instance.recentEmoji.removeListener(
      _refreshEmojiSuggestions,
    );
    _textController.dispose();
    _composerUndoController.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _inputFocusNode.removeListener(_prepareEmojiCompletion);
    _inputFocusNode.dispose();
    super.dispose();
  }

  /// Typing is room-wide, so a thread view shows none; it would suggest a
  /// reply in this very thread.
  Future<void> _loadTypingUsers() async {
    if (_isThread) {
      return;
    }
    final roomId = widget.roomId;
    try {
      final typing = await Hub.typingUsers(roomId);
      if (mounted && roomId == widget.roomId && !_hasTypingUsersUpdate) {
        setState(() => _typingUsers = typing.displayNames);
      }
    } on HubException {
      // The indicator appears with the next `typing_users` event instead.
    }
  }

  @override
  void _onMessagesApplied() {
    _requestRoomMembersForReadReceipts();
    _timelineChanges.value++;
    _voicePlayback.handleQueueChanged(_voiceQueue);
  }

  void _requestRoomMembersForReadReceipts() {
    if (_roomMembersLoaded ||
        _roomMembersLoad != null ||
        !_messages.any((message) => message.readReceipts.isNotEmpty)) {
      return;
    }
    _requestRoomMembers();
  }

  @override
  Future<void> _requestRoomMembers() async {
    if (_roomMembersLoaded && !_roomMembersStale) {
      return;
    }
    return _roomMembersLoad ??= _loadRoomMembers();
  }

  /// Members and power levels are room state; an open @mention list follows
  /// them at once, anything else when it next asks for the members.
  void _onRoomStateChanged(String roomId) {
    if (roomId != widget.roomId || !_roomMembersLoaded) {
      return;
    }
    _roomMembersStale = true;
    if (_mentions.query != null) {
      unawaited(_requestRoomMembers());
    }
  }

  Future<void> _loadRoomMembers() async {
    _roomMembersStale = false;
    final RoomMembers roomMembers;
    try {
      roomMembers = await Hub.roomMembers(widget.roomId);
    } on HubException {
      // Read receipts and mentions degrade gracefully without members; the
      // next request for them tries again.
      _roomMembersStale = _roomMembersLoaded;
      return;
    } finally {
      _roomMembersLoad = null;
    }
    if (!mounted) {
      return;
    }
    final members = roomMembers.members;
    setState(() {
      _roomMembers = members;
      _canNotifyRoom = roomMembers.canNotifyRoom;
      _roomMembersLoaded = true;
      _roomMembersRevision++;
    });
    _refreshMentionSuggestions();
    _memberProfiles.addMembers(members);
    // The state changed again while this load was under way.
    if (_roomMembersStale && _mentions.query != null) {
      unawaited(_requestRoomMembers());
    }
  }

  Map<String, List<_ReadReceiptUser>> _readReceiptsByMessageId() {
    if (_readReceiptsMessageRevision == _messageDataRevision &&
        _readReceiptsMembersRevision == _roomMembersRevision &&
        _readReceiptsJoinedMembersCount == _joinedMembersCount) {
      return _cachedReadReceiptsByMessageId;
    }

    final membersByUserId = {
      for (final member in _roomMembers) member.userId: member,
    };
    final latestOwnMessageIdByReader = <String, String>{};
    final readAtByReader = <String, DateTime?>{};
    String? latestOwnMessageId;
    for (final message in _messages) {
      if (message.isMe && !message.isSystem && message.eventId != null) {
        latestOwnMessageId = message.id;
      }
      if (latestOwnMessageId == null) {
        continue;
      }
      for (final receipt in message.readReceipts) {
        latestOwnMessageIdByReader[receipt.userId] = latestOwnMessageId;
        readAtByReader[receipt.userId] = receipt.timestamp;
      }
    }

    final isOneToOne = _joinedMembersCount == 2;
    final receiptsByMessageId = <String, List<_ReadReceiptUser>>{};
    for (final entry in latestOwnMessageIdByReader.entries) {
      final member = membersByUserId[entry.key];
      receiptsByMessageId
          .putIfAbsent(entry.value, () => <_ReadReceiptUser>[])
          .add(
            _ReadReceiptUser(
              userId: entry.key,
              displayName: member?.displayName ?? entry.key,
              avatarUrl: member?.avatarUrl,
              isSoleOtherMember: isOneToOne,
              readAt: isOneToOne ? readAtByReader[entry.key] : null,
            ),
          );
    }
    for (final readers in receiptsByMessageId.values) {
      readers.sort((a, b) => a.displayName.compareTo(b.displayName));
    }

    _readReceiptsMessageRevision = _messageDataRevision;
    _readReceiptsMembersRevision = _roomMembersRevision;
    _readReceiptsJoinedMembersCount = _joinedMembersCount;
    _cachedReadReceiptsByMessageId = receiptsByMessageId;
    return receiptsByMessageId;
  }

  @override
  void focusComposer() {
    if (_canFocusComposer) {
      _inputFocusNode.requestFocus();
    }
  }

  @override
  bool get _canFocusComposer =>
      !_selection.isActive &&
      !_isClosedToSending &&
      _inputFocusNode.context != null;

  @override
  void searchMessages() => unawaited(_openMessageSearch());

  @override
  void replyToAdjacentMessage({required bool older}) =>
      _moveReplyTarget(older: older);

  @override
  void showEvent(String eventId) => _jumpToEvent(eventId);

  late final Map<Type, Action<Intent>> _shortcutActions = {
    SearchRoomMessagesIntent: AppShortcutAction<SearchRoomMessagesIntent>(
      onInvoke: searchMessages,
    ),
    FocusComposerIntent: AppShortcutAction<FocusComposerIntent>(
      onInvoke: focusComposer,
      enabledWhen: () => _canFocusComposer && !_inputFocusNode.hasPrimaryFocus,
    ),
    ShowShortcutsHelpIntent: AppShortcutAction<ShowShortcutsHelpIntent>(
      onInvoke: () => unawaited(showShortcutsHelpDialog(context)),
    ),
    ReplyToAdjacentMessageIntent:
        AppShortcutAction<ReplyToAdjacentMessageIntent>.withIntent(
          onInvoke: (intent) => replyToAdjacentMessage(older: intent.older),
          enabledWhen: () => _canMoveReplyTarget,
        ),
    JumpToDateIntent: AppShortcutAction<JumpToDateIntent>(
      onInvoke: () => unawaited(_pickDateToJumpTo()),
      enabledWhen: () => _canJumpToDate && !_isThread,
    ),
  };

  void _onRoomKeyDownload(RoomKeyDownload result) {
    if (!mounted || result.roomId != widget.roomId) {
      return;
    }
    setState(() {
      _keyDownload = result.isComplete ? null : result;
    });
  }

  Future<void> _retryDecryption() async {
    final roomId = widget.roomId;
    setState(() {
      _isRetryingDecryption = true;
    });
    HubException? error;
    try {
      // On success the outcome arrives as a `roomKeyDownload` event.
      await Hub.retryRoomDecryption(roomId);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted || roomId != widget.roomId) {
      return;
    }
    setState(() {
      _isRetryingDecryption = false;
      if (error != null) {
        _keyDownload = RoomKeyDownload(
          roomId: roomId,
          status: RoomKeyDownloadStatus.failed,
          errorCode: error.code,
          details: error.details,
        );
      }
    });
  }

  void _openPredecessor(RoomPredecessor predecessor) {
    MatrixLinkRouter.instance.open(
      MatrixRoomLink(predecessor.roomId, via: predecessor.via),
    );
  }

  void _openEncryptionSettings() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const EncryptionPage()));
  }

  void _openChatBackground() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => ChatBackgroundPage(roomId: widget.roomId),
      ),
    );
  }

  void _openRoomDetails() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => RoomDetailsPage(
          roomId: widget.roomId,
          roomName: _roomName,
          onLeaveRoom: _onLeaveRoom,
        ),
      ),
    );
  }

  @override
  void _openThread(
    String rootEventId, {
    bool focusComposer = false,
    String? jumpToEventId,
  }) {
    final roomWidth = context.size?.width ?? 0;
    if (roomWidth >= _threadSidePaneMinRoomWidth) {
      // The pane narrows the room's timeline, whose rows then rewrap; the
      // root the user opened the thread from stays where they saw it.
      if (_sidePaneThreadRootEventId == null) {
        _messageListKey.currentState?.keepEventInPlace(rootEventId);
      }
      // A new pane for a jump, so an open pane of the same thread shows the
      // target too.
      final needsNewPane =
          _sidePaneThreadRootEventId != rootEventId || jumpToEventId != null;
      setState(() {
        if (needsNewPane) {
          _sidePaneThreadRootEventId = rootEventId;
          _sidePaneThreadKey = GlobalKey();
        }
        _sidePaneThreadJumpEventId = jumpToEventId;
        _focusSidePaneThreadComposer = focusComposer;
      });
      if (focusComposer && !needsNewPane) {
        if (_sidePaneThreadKey?.currentState
            case final ChatRoomShortcutTarget openPane) {
          openPane.focusComposer();
        }
      }
      return;
    }
    _closeSidePaneThread();
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (routeContext) => ChatRoomPage(
            roomId: widget.roomId,
            roomName: _roomName,
            threadRootEventId: rootEventId,
            initialJumpEventId: jumpToEventId,
            directUserId: widget.directUserId,
            successor: _successor,
            timelineFactory: widget.timelineFactory,
            focusComposerOnOpen: focusComposer,
            onBack: () => Navigator.of(routeContext).pop(),
          ),
        ),
      ),
    );
  }

  void _closeSidePaneThread() {
    final threadRootEventId = _sidePaneThreadRootEventId;
    if (threadRootEventId == null) {
      return;
    }
    // As when it opened, the rewrapping timeline keeps the root in place.
    _messageListKey.currentState?.keepEventInPlace(threadRootEventId);
    setState(() {
      _sidePaneThreadRootEventId = null;
      _sidePaneThreadKey = null;
      _sidePaneThreadJumpEventId = null;
    });
  }

  Future<void> _openThreadsList() async {
    final rootEventId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (context) =>
            ThreadListPage(roomId: widget.roomId, roomName: _roomName),
      ),
    );
    if (mounted && rootEventId != null) {
      _openThread(rootEventId);
    }
  }

  @override
  void _handleTwoPaneTransition() {
    final isTwoPane = MediaQuery.widthOf(context) >= kTwoPaneBreakpoint;
    final route = ModalRoute.of(context);
    if (!isTwoPane ||
        widget.onEnterTwoPane == null ||
        _hasHandledTwoPaneTransition ||
        route?.isCurrent != true) {
      return;
    }

    _hasHandledTwoPaneTransition = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && ModalRoute.of(context)?.isCurrent == true) {
        widget.onEnterTwoPane?.call();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    _handleTwoPaneTransition();
    final roomContent = KeyedSubtree(
      key: _roomContentKey,
      child: Actions(
        actions: _shortcutActions,
        child: _buildTimelineContent(context),
      ),
    );
    final threadRootEventId = _sidePaneThreadRootEventId;
    if (threadRootEventId == null) {
      _noteRoomTimelineShown(isShown: true);
      return roomContent;
    }

    Widget buildThreadPane({required bool isBesideRoomTimeline}) =>
        ChatRoomPage(
          key: _sidePaneThreadKey,
          roomId: widget.roomId,
          roomName: _roomName,
          threadRootEventId: threadRootEventId,
          initialJumpEventId: _sidePaneThreadJumpEventId,
          directUserId: widget.directUserId,
          successor: _successor,
          timelineFactory: widget.timelineFactory,
          focusComposerOnOpen: _focusSidePaneThreadComposer,
          backIcon: Icons.close,
          onBack: _closeSidePaneThread,
          isBesideRoomTimeline: isBesideRoomTimeline,
        );
    return LayoutBuilder(
      builder: (context, constraints) {
        // Shrinking the window below the side-pane width lets the thread take
        // over the whole room area until it is closed.
        final isThreadTakingOver =
            constraints.maxWidth < _threadSidePaneMinRoomWidth;
        _noteRoomTimelineShown(isShown: !isThreadTakingOver);
        if (isThreadTakingOver) {
          return Stack(
            children: [
              Offstage(child: roomContent),
              buildThreadPane(isBesideRoomTimeline: false),
            ],
          );
        }
        final threadPaneWidth = (constraints.maxWidth * 0.4)
            .clamp(360.0, 480.0)
            .toDouble();
        return Row(
          children: [
            Expanded(child: roomContent),
            VerticalDivider(
              width: 1,
              thickness: 1,
              color: Theme.of(context).colorScheme.outlineVariant,
            ),
            SizedBox(
              width: threadPaneWidth,
              child: buildThreadPane(isBesideRoomTimeline: true),
            ),
          ],
        );
      },
    );
  }

  Widget _buildTimelineContent(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final colorScheme = Theme.of(context).colorScheme;
    final chatFontScale = settings.chatFontScale;

    final isSelecting = _selection.isActive;

    return PopScope(
      canPop: !isSelecting,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _selection.clear();
        }
      },
      child: _buildScaffold(context, colorScheme, chatFontScale),
    );
  }

  Widget _buildScaffold(
    BuildContext context,
    ColorScheme colorScheme,
    double chatFontScale,
  ) {
    final isSelecting = _selection.isActive;

    return Scaffold(
      resizeToAvoidBottomInset: true,
      backgroundColor: colorScheme.surface,
      body: AttachmentDropRegion(
        enabled: _canAddAttachments && !isSelecting,
        onDrop: _dropAttachments,
        child: Material(
          color: colorScheme.surface,
          child: Column(
            children: [
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                child: isSelecting
                    ? _SelectionHeader(
                        key: const ValueKey('selection-header'),
                        selection: _selection,
                        onClose: _selection.clear,
                        onCopy: () => unawaited(_copySelectedMessages()),
                        onForward: () => unawaited(_forwardSelectedMessages()),
                        onDelete: () => unawaited(_deleteSelectedMessages()),
                      )
                    : _isThread
                    ? _ThreadHeader(
                        key: const ValueKey('thread-header'),
                        roomName: _roomName,
                        chatFontScale: chatFontScale,
                        onBack: widget.onBack,
                        backIcon: widget.backIcon,
                      )
                    : _ChatHeader(
                        key: const ValueKey('room-header'),
                        roomId: widget.roomId,
                        roomName: _roomName,
                        directUserId: widget.directUserId,
                        joinedMembersCount: _joinedMembersCount,
                        chatFontScale: chatFontScale,
                        onBack: widget.onBack,
                        onSearch: () => unawaited(_openMessageSearch()),
                        onOpenRoomDetails: _openRoomDetails,
                        onOpenChatBackground: _openChatBackground,
                        onOpenThreads: () => unawaited(_openThreadsList()),
                        onJumpToDate: _canJumpToDate
                            ? () => unawaited(_pickDateToJumpTo())
                            : null,
                        onLeaveRoom: _onLeaveRoom,
                        isLeaveRoomPending: widget.isLeaveRoomPending,
                      ),
              ),
              VoicePlaybackBar(
                shownRoomId: widget.roomId,
                shownThreadRootEventIds: {
                  widget.threadRootEventId,
                  if (widget.isBesideRoomTimeline) null,
                  ?_sidePaneThreadRootEventId,
                },
              ),
              if (_keyDownload case final keyDownload?)
                KeyDownloadBanner(
                  result: keyDownload,
                  isRetrying: _isRetryingDecryption,
                  onRetry: _retryDecryption,
                  onOpenEncryptionSettings: _openEncryptionSettings,
                  onDismiss: () => setState(() {
                    _keyDownload = null;
                  }),
                ),
              if (_pinnedMessages case final pinnedMessages?
                  when !_pinnedBannerSelection.isEmpty)
                _PinnedMessagesBanner(
                  roomId: widget.roomId,
                  pinnedMessages: pinnedMessages,
                  selection: _pinnedBannerSelection,
                  onTap: _showNextPinnedMessage,
                  onViewAll: () => unawaited(_openPinnedMessages()),
                ),
              if (!_isThread)
                KnockRequestsBanner(
                  key: ValueKey('knock-requests-${widget.roomId}'),
                  roomId: widget.roomId,
                ),
              Expanded(
                child: ChatBackgroundLayer(
                  roomId: widget.roomId,
                  child: _hasTimelineOpenFailed && _messages.isEmpty
                      ? _TimelineUnavailable(onRetry: _reopenTimeline)
                      : _isLoading
                      ? const Center(child: CircularProgressIndicator())
                      : Stack(
                          children: [
                            Visibility(
                              visible: !_hidesMessagesUntilPlaced,
                              maintainState: true,
                              maintainAnimation: true,
                              maintainSize: true,
                              child: NotificationListener<Notification>(
                                onNotification: _handleListNotification,
                                child: _MemberProfilesScope(
                                  notifier: _memberProfiles,
                                  child: _MessageList(
                                    key: _messageListKey,
                                    unreadDividerMessageId:
                                        _unreadDividerMessageId,
                                    messages: _messages,
                                    replyTargets: _timelineMessages,
                                    extentRevision: _messageExtentRevision,
                                    messageRevision: _messageDataRevision,
                                    readReceiptsByMessageId:
                                        _readReceiptsByMessageId(),
                                    typingUsers: _typingUsers,
                                    scrollController: _scrollController,
                                    history: (
                                      isLoading:
                                          _pagination.isLoadingPreviousMessages,
                                      hasMore:
                                          _pagination.hasMorePreviousMessages,
                                      hasFailed: _pagination
                                          .hasPreviousMessagesLoadFailed,
                                      onRetry:
                                          _pagination.retryPreviousMessages,
                                      onOpenPredecessor: switch (_predecessor) {
                                        final predecessor? when !_isThread =>
                                          () => _openPredecessor(predecessor),
                                        _ => null,
                                      },
                                    ),
                                    rowInputs: (
                                      roomId: widget.roomId,
                                      threadRootEventId:
                                          widget.threadRootEventId,
                                      focusedEventId:
                                          _focusedTimeline?.focusedEventId,
                                      chatFontScale: chatFontScale,
                                      timelineGeneration: _timelineGeneration,
                                      interactionRevision:
                                          _messageInteractionRevision,
                                      selection: _selection,
                                      dissolveCaptures: _animateMessageDeletion
                                          ? _dissolveCaptures
                                          : null,
                                      actions: _messageRowActions,
                                    ),
                                    dissolvingMessages: _dissolvingMessages,
                                  ),
                                ),
                              ),
                            ),
                            if (_hidesMessagesUntilPlaced)
                              const Center(child: CircularProgressIndicator()),
                            PositionedDirectional(
                              end: _jumpButtonGap,
                              bottom: _jumpButtonGap,
                              child: _JumpToBottomButton(
                                isShown: _showJumpToBottomButton,
                                newMessageCount: _newMessageCount,
                                heroTag:
                                    'jump-to-bottom-${widget.roomId}-${widget.threadRootEventId}',
                                tooltip: _isFocused
                                    ? context.l10n.chatRoomJumpToLatest
                                    : context.l10n.chatRoomScrollToBottom,
                                onPressed: _onJumpToBottomPressed,
                              ),
                            ),
                            PositionedDirectional(
                              end: _jumpButtonGap,
                              bottom: _jumpButtonGap + _jumpButtonStep,
                              child: _JumpBackButton(
                                isShown: _hasReturnPoints,
                                heroTag:
                                    'jump-back-${widget.roomId}-${widget.threadRootEventId}',
                                onPressed: _returnToPreviousPoint,
                              ),
                            ),
                            _UnreadMentionsButton(
                              count: _pendingMentionEventIds.length,
                              buttonsBelow:
                                  (_showJumpToBottomButton ? 1 : 0) +
                                  (_hasReturnPoints ? 1 : 0),
                              heroTag: 'unread-mentions-${widget.roomId}',
                              onPressed: _jumpToNextUnreadMention,
                            ),
                          ],
                        ),
                ),
              ),
              // Identity changes concern the whole room, which only its main
              // view follows.
              if (!_isThread && !isSelecting)
                IdentityWarningBanner(
                  key: ValueKey('identity-warnings-${widget.roomId}'),
                  roomId: widget.roomId,
                ),
              if (_successor case final successor? when !isSelecting)
                RoomReplacedBanner(
                  key: ValueKey('room-replaced-${widget.roomId}'),
                  roomId: widget.roomId,
                  successor: successor,
                )
              else if (_lostMembership case final membership? when !isSelecting)
                RoomLeftBanner(
                  key: ValueKey('room-left-${widget.roomId}'),
                  membership: membership,
                ),
              // Kept mounted while hidden so a half-written draft, reply or
              // voice recording survives a round trip through selection mode.
              Visibility(
                visible: !isSelecting && !_isClosedToSending,
                maintainState: true,
                child: _ComposeBar(
                  textController: _textController,
                  focusNode: _inputFocusNode,
                  undoController: _composerUndoController,
                  isPreparingAttachments: _isPreparingAttachments,
                  attachmentFailure: _attachmentFailure,
                  onDismissAttachmentFailure: _dismissAttachmentFailure,
                  sendFailure: _sendFailure,
                  voice: _voiceComposer,
                  replyingToMessage: _replyingToMessage,
                  editingMessage: _editingMessage,
                  hintText: _isThread
                      ? context.l10n.composeThreadReplyHint
                      : context.l10n.composeMessageHint,
                  chatFontScale: chatFontScale,
                  onSend: _submitComposeAction,
                  onPickMedia: _pickMedia,
                  onCaptureMedia: _captureMedia,
                  onTakePhoto: _takePhoto,
                  onRecordVideo: _recordVideo,
                  onPickFile: _pickAndSendFile,
                  onPasteAttachments: AttachmentTransfer.instance.isSupported
                      ? _pasteAttachments
                      : null,
                  onCreatePoll: _showCreatePollDialog,
                  onOpenImagePacks: _openImagePackPicker,
                  onCancelReply: _cancelReply,
                  onCancelEdit: _cancelEdit,
                  onResumePendingEdit: _isShowingPendingEdit
                      ? _resumePendingEdit
                      : null,
                  mentions: _mentions,
                  onSelectMention: _selectMention,
                  emoji: _emoji,
                  onSelectEmoji: _selectEmoji,
                  commands: _commands,
                  onSelectCommand: _selectCommand,
                  onFormatAction: _applyFormatAction,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

const double _jumpButtonGap = 16;

/// A small floating action button and the gap above it.
const double _jumpButtonStep = 40 + 12;

/// Fades one of the buttons over the timeline in and out. While gone it takes
/// no taps and reads as nothing to assistive technology.
class _JumpButtonVisibility extends StatelessWidget {
  final bool isShown;
  final Widget child;

  const _JumpButtonVisibility({required this.isShown, required this.child});

  @override
  Widget build(BuildContext context) {
    final duration = _jumpButtonDuration(context);
    return AnimatedScale(
      scale: isShown ? 1 : 0.85,
      duration: duration,
      curve: Curves.easeOutCubic,
      child: AnimatedOpacity(
        opacity: isShown ? 1 : 0,
        duration: duration,
        curve: Curves.easeOutCubic,
        child: IgnorePointer(
          ignoring: !isShown,
          child: ExcludeSemantics(excluding: !isShown, child: child),
        ),
      ),
    );
  }
}

Duration _jumpButtonDuration(BuildContext context) =>
    MediaQuery.disableAnimationsOf(context)
    ? Duration.zero
    : const Duration(milliseconds: 160);

/// Leads to the room's oldest unread mention the user has not jumped to yet,
/// counting those left, above the [buttonsBelow] other buttons that show.
class _UnreadMentionsButton extends StatelessWidget {
  final int count;
  final int buttonsBelow;
  final Object heroTag;
  final VoidCallback onPressed;

  const _UnreadMentionsButton({
    required this.count,
    required this.buttonsBelow,
    required this.heroTag,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final isShown = count > 0;
    return AnimatedPositionedDirectional(
      duration: _jumpButtonDuration(context),
      curve: Curves.easeOutCubic,
      end: _jumpButtonGap,
      bottom: _jumpButtonGap + buttonsBelow * _jumpButtonStep,
      child: _JumpButtonVisibility(
        isShown: isShown,
        child: Badge(
          isLabelVisible: isShown,
          backgroundColor: colorScheme.primary,
          textColor: colorScheme.onPrimary,
          label: Text(
            count > _maxShownNewMessageCount
                ? '$_maxShownNewMessageCount+'
                : '$count',
            semanticsLabel: l10n.chatRoomUnreadMentionCount(count),
          ),
          child: FloatingActionButton.small(
            heroTag: heroTag,
            tooltip: l10n.chatRoomNextUnreadMention,
            onPressed: onPressed,
            child: const Icon(Icons.alternate_email),
          ),
        ),
      ),
    );
  }
}

/// Leads back to where the last jump left off, which may be anywhere in the
/// history, so it looks unlike the button to the newest messages below it.
class _JumpBackButton extends StatelessWidget {
  final bool isShown;
  final Object heroTag;
  final VoidCallback onPressed;

  const _JumpBackButton({
    required this.isShown,
    required this.heroTag,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return _JumpButtonVisibility(
      isShown: isShown,
      child: FloatingActionButton.small(
        heroTag: heroTag,
        tooltip: isShown ? context.l10n.chatRoomJumpBack : null,
        onPressed: onPressed,
        backgroundColor: colorScheme.tertiaryContainer,
        foregroundColor: colorScheme.onTertiaryContainer,
        child: const Icon(Icons.undo),
      ),
    );
  }
}

/// Leads to the newest messages and counts those from others that arrived
/// below what the user has read.
class _JumpToBottomButton extends StatelessWidget {
  final bool isShown;
  final int newMessageCount;
  final Object heroTag;
  final String tooltip;
  final VoidCallback onPressed;

  const _JumpToBottomButton({
    required this.isShown,
    required this.newMessageCount,
    required this.heroTag,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    return _JumpButtonVisibility(
      isShown: isShown,
      child: Badge(
        isLabelVisible: newMessageCount > 0,
        backgroundColor: colorScheme.primary,
        textColor: colorScheme.onPrimary,
        label: newMessageCount > _maxShownNewMessageCount
            ? Text(
                '$_maxShownNewMessageCount+',
                semanticsLabel: l10n.chatRoomManyNewMessages,
              )
            : Text(
                '$newMessageCount',
                semanticsLabel: l10n.chatRoomNewMessageCount(newMessageCount),
              ),
        child: FloatingActionButton.small(
          heroTag: heroTag,
          tooltip: tooltip,
          onPressed: onPressed,
          child: const Icon(Icons.arrow_downward),
        ),
      ),
    );
  }
}
