import 'dart:async';
import 'dart:collection';
import 'dart:io';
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

import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/media_file.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_media.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/models/transfer.dart';
import 'package:meteor/models/typing_users.dart';
import 'package:meteor/pages/chat_room/composer_key_handler.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/chat_room/image_mosaic.dart';
import 'package:meteor/pages/chat_room/key_download_banner.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/pages/forward_message_page.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/thread_list_page.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/pages/video_player_page.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/attachments/attachment_transfer.dart';
import 'package:meteor/services/attachments/file_transfer.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/cancellation.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/file_downloads.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/message_image_repository.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/playback_problem.dart';
import 'package:meteor/services/presence_store.dart';
import 'package:meteor/services/transfers.dart';
import 'package:meteor/services/typing_notice_sender.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/anchored_context_menu.dart';
import 'package:meteor/widgets/attachment_drop_region.dart';
import 'package:meteor/widgets/attachment_paste_actions.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/blurhash_placeholder.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/widgets/playback_problem_view.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/widgets/transfer_progress.dart';
import 'package:meteor/widgets/transfers_button.dart';
import 'package:meteor/widgets/user_presence.dart';

part 'chat_room_header.dart';
part 'message_list.dart';
part 'message_bubble.dart';
part 'image_gallery.dart';
part 'image_editor.dart';
part 'message_audio_repository.dart';
part 'message_file.dart';
part 'attachment_send_sheet.dart';
part 'message_audio_transcription.dart';
part 'message_text.dart';
part 'message_selection.dart';
part 'jump_highlight.dart';
part 'message_spoiler.dart';
part 'compose_bar.dart';
part 'image_pack_picker.dart';
part 'thread_summary.dart';
part 'pinned_messages_banner.dart';
part 'pinned_messages_page.dart';
part 'history_pagination_backoff.dart';
part 'room_media_page.dart';

/// Forgets the media, previews and per-room state the chat room keeps across
/// visits, so none of it outlives the account it was loaded for.
void clearChatRoomCaches() {
  _MessageAudioRepository.instance.clear();
  _MessageAudioTranscriptionRepository.instance.clear();
  _SpoilerReveals.instance.clear();
  _ImagePackStore.instance.clear();
  _ThreadLatestReply.clearCache();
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

class _PendingVoiceRecording {
  final String path;
  final String fileName;
  final String mimeType;
  final Duration duration;

  const _PendingVoiceRecording({
    required this.path,
    required this.fileName,
    required this.mimeType,
    required this.duration,
  });
}

class _ReadReceiptUser {
  final String userId;
  final String displayName;
  final String? avatarUrl;

  const _ReadReceiptUser({
    required this.userId,
    required this.displayName,
    this.avatarUrl,
  });
}

class _VoiceRecordingFormat {
  final AudioEncoder encoder;
  final String extension;
  final String mimeType;
  final int bitRate;
  final int sampleRate;

  const _VoiceRecordingFormat({
    required this.encoder,
    required this.extension,
    required this.mimeType,
    required this.bitRate,
    required this.sampleRate,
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

  /// The other member of a direct chat; the header shows their presence.
  final String? directUserId;
  final VoidCallback? onBack;
  final IconData backIcon;
  final VoidCallback? onEnterTwoPane;
  final VoidCallback? onLeaveRoom;
  final bool isLeaveRoomPending;
  final bool focusComposerOnOpen;

  const ChatRoomPage({
    super.key,
    required this.roomId,
    required this.roomName,
    this.threadRootEventId,
    this.initialJumpEventId,
    this.timelineFactory = NativeTimeline.new,
    this.directUserId,
    this.onBack,
    this.backIcon = Icons.arrow_back,
    this.onEnterTwoPane,
    this.onLeaveRoom,
    this.isLeaveRoomPending = false,
    this.focusComposerOnOpen = false,
  });

  @override
  State<ChatRoomPage> createState() => _ChatRoomPageState();
}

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

  const _PendingJump.event(String this.eventId, {this.animate = true})
    : messageId = null;

  const _PendingJump.message(String this.messageId)
    : eventId = null,
      animate = true;

  bool matches(ChatMessage message) =>
      eventId != null ? message.eventId == eventId : message.id == messageId;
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
}

class _ChatRoomPageState extends State<ChatRoomPage>
    implements ChatRoomShortcutTarget {
  static const int _defaultPreviousMessagesPageSize = 80;
  static const int _expandedPreviousMessagesPageSize = 100;
  static const int _viewportFillPreviousMessagesPageLimit = 4;
  static const int _missingReplyBackfillPageLimit = 12;
  static const int _newerMessagesPageSize = 40;
  static const double _newerMessagesPrefetchViewportFraction = 1.5;
  static const int _initialPreviousMessagesTargetBacklog = 120;
  static const int _maxPreviousMessagesTargetBacklog = 1024;
  static const double _previousMessagesHighWatermarkMultiplier = 1.5;
  static const double _historyBoundaryViewportFraction = 0.25;
  static const double _jumpToBottomButtonViewportThreshold = 1;
  static const Duration _previousMessagesBacklogGrowthCooldown = Duration(
    seconds: 4,
  );
  static const double _threadSidePaneMinRoomWidth = 820;

  final FormattingTextEditingController _textController =
      FormattingTextEditingController();
  final ScrollController _scrollController = ScrollController();
  final GlobalKey<_MessageListState> _messageListKey =
      GlobalKey<_MessageListState>();
  final ImagePicker _imagePicker = ImagePicker();
  final AudioRecorder _audioRecorder = AudioRecorder();

  late final FocusNode _inputFocusNode;
  final MessageSelectionController _selection = MessageSelectionController();
  late ChatTimelineSource _liveTimeline;
  late StreamSubscription<int> _liveTimelineChangesSubscription;

  /// Shown instead of [_liveTimeline] after jumping to a message that was not
  /// loaded; the live timeline stays open meanwhile, so going back is instant.
  ChatTimelineSource? _focusedTimeline;
  StreamSubscription<int>? _focusedTimelineChangesSubscription;

  /// Bumped to drop the result of a focused timeline that is still loading.
  int _focusRequestGeneration = 0;

  /// A focused timeline loaded for a message search result while the search
  /// page is still open, shown once it closes with that result.
  _PreparedFocus? _preparedSearchFocus;

  /// Bumped to drop a focused timeline for a search result that is still
  /// loading once nothing will show it anymore.
  int _searchFocusGeneration = 0;
  bool _hasMoreNewerMessages = false;
  bool _isLoadingNewerMessages = false;
  final HistoryPaginationBackoff _newerMessagesBackoff =
      HistoryPaginationBackoff();
  late final StreamSubscription<RoomKeyDownload> _keyDownloadSubscription;
  late final StreamSubscription<PinnedMessages> _pinnedMessagesSubscription;
  late final StreamSubscription<SyncStatus> _syncStatusSubscription;
  SyncState? _lastSyncState;
  PinnedMessages? _pinnedMessages;
  PinnedBannerSelection _pinnedBannerSelection = PinnedBannerSelection.empty;

  /// What the list shows: [_timelineMessages] without the deleted messages
  /// the user chose to hide.
  List<ChatMessage> _messages = [];

  /// Everything the shown timeline holds. Replies and drafts are resolved
  /// against it, so a hidden deleted message still reads as deleted there.
  List<ChatMessage> _timelineMessages = [];
  bool _showDeletedMessages = true;
  late final StreamSubscription<TypingUsers> _typingUsersSubscription;
  late StreamSubscription<RoomSummary> _roomUpdatesSubscription;

  /// The room's name as sync last reported it, which may be newer than the
  /// one this page was opened with.
  String? _syncedRoomName;

  String get _roomName => _syncedRoomName ?? widget.roomName;
  List<String> _typingUsers = const [];
  bool _hasTypingUsersUpdate = false;
  late TypingNoticeSender _typingNotices;
  String? _lastReadReceiptMessageId;

  /// The latest incomplete key backup download, or `null` once dismissed.
  RoomKeyDownload? _keyDownload;
  bool _isRetryingDecryption = false;
  _PendingJump? _pendingJump;
  bool _canSend = false;
  bool _hasHandledTwoPaneTransition = false;
  bool _isLoading = true;
  bool _isLoadingPreviousMessages = false;
  bool _hasMorePreviousMessages = true;
  bool _hasPreviousMessagesLoadFailed = false;
  bool _hasTimelineOpenFailed = false;
  final HistoryPaginationBackoff _previousMessagesBackoff =
      HistoryPaginationBackoff();
  Timer? _previousMessagesRetryTimer;
  int _viewportFillPreviousMessagesPageCount = 0;
  int _previousMessagesTargetBacklog = _initialPreviousMessagesTargetBacklog;
  bool _isFillingPreviousMessagesBacklog = false;
  bool _queuedPreviousMessagesLoad = false;
  bool _isPreparingAttachments = false;
  bool _isPreviewingAttachments = false;

  /// The last attempt to add attachments, if it failed. Shown above the
  /// composer, where it happened, with a way to try it again.
  _AttachmentFailure? _attachmentFailure;
  bool _isRecordingVoice = false;
  bool _isBackfillingMissingReplies = false;
  bool _showJumpToBottomButton = false;
  Stopwatch? _voiceRecordingStopwatch;
  String? _voiceRecordingPath;
  _PendingVoiceRecording? _pendingVoiceRecording;

  /// The recording stays in the composer until the send queue has stored it,
  /// so a recording that could not be queued is still there to send again.
  /// Its file belongs to the send until then.
  _PendingVoiceRecording? _queueingVoiceRecording;
  ChatMessage? _replyingToMessage;
  ChatMessage? _editingMessage;
  FormattedText? _editingOriginalText;

  /// The reply or edit target of a restored draft while it is shown as a
  /// stand-in, until the timeline loads the real message.
  String? _unresolvedDraftTargetEventId;

  /// The drafts of this room or thread live in their controller; the
  /// composer only shows them.
  late ComposerDraftAttachment _drafts;

  /// The draft the composer shows, as last taken from or given to
  /// [_drafts].
  ComposerDraft _shownDraft = ComposerDraft.empty;
  bool _isShowingDraft = false;
  bool _hasShownInitialDraft = false;
  bool _isShowingPendingEdit = false;

  /// The message just picked for editing, which may not be in [_messages].
  ChatMessage? _editTargetMessage;
  String? _sidePaneThreadRootEventId;
  GlobalKey? _sidePaneThreadKey;
  String? _sidePaneThreadJumpEventId;
  bool _focusSidePaneThreadComposer = false;
  final GlobalKey _roomContentKey = GlobalKey();

  bool get _isThread => widget.threadRootEventId != null;
  ChatTimelineSource get _timeline => _focusedTimeline ?? _liveTimeline;
  bool get _isFocused => _focusedTimeline != null;
  DateTime? _lastPreviousMessagesBacklogGrowthAt;
  int _messageExtentRevision = 0;
  int _messageDataRevision = 0;
  // Bumped when bubble-visible state that is only reachable through
  // callbacks (e.g. pending reaction toggles) changes.
  int _messageInteractionRevision = 0;
  int _roomMembersRevision = 0;
  int _readReceiptsMessageRevision = -1;
  int _readReceiptsMembersRevision = -1;
  Map<String, List<_ReadReceiptUser>> _cachedReadReceiptsByMessageId = const {};
  int _missingReplyBackfillPagesRequested = 0;
  final Set<String> _missingReplyEventIds = <String>{};
  final Map<String, Set<String>> _pendingReactionToggles = {};
  final List<MentionTarget> _mentionEntries = [];
  final Map<String, ImagePackImage> _emoticonsByShortcode = {};
  List<RoomMember> _roomMembers = [];
  bool _roomMembersRequested = false;
  bool _roomMembersLoaded = false;
  String? _mentionQuery;

  @override
  void initState() {
    super.initState();
    _textController.addListener(_onTextChanged);
    _scrollController.addListener(_onScroll);
    _inputFocusNode = FocusNode(
      onKeyEvent: ComposerKeyHandler(
        controller: _textController,
        onSend: _submitComposeAction,
        onFormatAction: (action) => unawaited(_applyFormatAction(action)),
        onCancel: _cancelReplyOrEdit,
        enterAction: (event) => messageEnterActionIn(context, event),
      ).handle,
    );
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
    _typingUsersSubscription = HubEvents.typingUsers.listen((typing) {
      if (mounted && !_isThread && typing.roomId == widget.roomId) {
        _hasTypingUsersUpdate = true;
        setState(() => _typingUsers = typing.displayNames);
      }
    });
    _listenToRoomUpdates();
    _typingNotices = TypingNoticeSender(widget.roomId);
    unawaited(_loadTypingUsers());
    _drafts = _attachDrafts();
    _attachTimeline();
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
    final showDeletedMessages =
        AppSettingsScope.maybeOf(context)?.showDeletedMessages ?? true;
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
          if (mounted && room.name != _roomName) {
            setState(() => _syncedRoomName = room.name);
          }
        });
  }

  @override
  void didUpdateWidget(covariant ChatRoomPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomName != widget.roomName) {
      _syncedRoomName = null;
    }
    if (oldWidget.roomId != widget.roomId) {
      unawaited(_roomUpdatesSubscription.cancel());
      _syncedRoomName = null;
      _listenToRoomUpdates();
    }
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.threadRootEventId != widget.threadRootEventId) {
      _MessageAudioPlaybackController.instance.stopForRoom(oldWidget.roomId);
      _sidePaneThreadRootEventId = null;
      _sidePaneThreadKey = null;
      _sidePaneThreadJumpEventId = null;
      _pendingJump = null;
      _showJumpToBottomButton = false;
      _lastReadReceiptMessageId = null;
      _keyDownload = null;
      _selection.clear();
      _pinnedMessages = null;
      _pinnedBannerSelection = PinnedBannerSelection.empty;
      _hasTimelineOpenFailed = false;
      _clearPreviousMessagesLoadFailure();
      _typingNotices.stop();
      _typingNotices = TypingNoticeSender(widget.roomId);
      _typingUsers = const [];
      _hasTypingUsersUpdate = false;
      unawaited(_loadTypingUsers());
      _detachDrafts();
      _resetComposer();
      _drafts = _attachDrafts();
      _showDrafts();
      _detachTimeline();
      _attachTimeline();
    }
  }

  @override
  void dispose() {
    _MessageAudioPlaybackController.instance.stopForRoom(widget.roomId);
    _detachDrafts();
    _detachTimeline();
    _preparedSearchFocus?.timeline.dispose();
    _preparedSearchFocus = null;
    HardwareKeyboard.instance.removeHandler(_handleSelectionEscape);
    _selection.dispose();
    _keyDownloadSubscription.cancel();
    _pinnedMessagesSubscription.cancel();
    _syncStatusSubscription.cancel();
    _typingUsersSubscription.cancel();
    unawaited(_roomUpdatesSubscription.cancel());
    _typingNotices.stop();
    _previousMessagesRetryTimer?.cancel();
    _audioRecorder.dispose();
    final pendingVoiceRecording = _pendingVoiceRecording;
    if (pendingVoiceRecording != null) {
      _deleteUnqueuedVoiceRecording(pendingVoiceRecording);
    }
    final voiceRecordingPath = _voiceRecordingPath;
    if (voiceRecordingPath != null) {
      unawaited(_deleteFileIfExists(voiceRecordingPath));
    }
    _textController.dispose();
    _scrollController.removeListener(_onScroll);
    _scrollController.dispose();
    _inputFocusNode.dispose();
    super.dispose();
  }

  bool _cancelReplyOrEdit() {
    if (_editingMessage != null) {
      _cancelEdit();
      return true;
    }
    if (_replyingToMessage != null) {
      _cancelReply();
      return true;
    }
    return false;
  }

  void _onTextChanged() {
    final canSend =
        _textController.text.trim().isNotEmpty ||
        _pendingVoiceRecording != null ||
        (_editingMessage?.hasAttachment ?? false);
    if (canSend != _canSend) {
      setState(() {
        _canSend = canSend;
      });
    }
    _updateMentionQuery();
    if (_isShowingDraft) {
      _typingNotices.reset(_textController.text);
    } else {
      _typingNotices.composerChanged(_textController.text);
    }
    _reportComposerChange();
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

  ComposerDraftAttachment _attachDrafts() {
    final attachment = ComposerDraftRegistry.instance.attach(
      widget.roomId,
      widget.threadRootEventId,
      isComposerBusy: () => _pendingVoiceRecording != null || _isRecordingVoice,
    );
    attachment.controller.addListener(_showDrafts);
    return attachment;
  }

  void _detachDrafts() {
    _drafts.controller.removeListener(_showDrafts);
    unawaited(_drafts.detach());
  }

  void _reportComposerChange() {
    if (_isShowingDraft) {
      return;
    }
    final draft = _composerDraft();
    _shownDraft = draft;
    _drafts.controller.updateShown(draft);
  }

  /// Shows what the draft controller holds, unless the composer already does,
  /// so that typing is not interrupted by changes it caused itself.
  void _showDrafts() {
    if (!mounted) {
      return;
    }
    final drafts = _drafts.controller;
    final shown = drafts.shown;
    if (shown != _shownDraft || (_editingMessage != null) != drafts.isEditing) {
      _isShowingDraft = true;
      try {
        _applyDraft(shown, targetMessage: _editTargetMessage);
      } finally {
        _isShowingDraft = false;
      }
      _shownDraft = shown;
    }
    if (drafts.hasPendingEdit != _isShowingPendingEdit) {
      setState(() => _isShowingPendingEdit = drafts.hasPendingEdit);
    }
    _editTargetMessage = null;
  }

  ComposerDraft _composerDraft() {
    final editEventId = _editingMessage?.eventId;
    final replyEventId = _replyingToMessage?.eventId;
    return composerDraftOf(
      _textController.formattedText,
      mentions: _mentionEntries,
      emoticonUrlsByShortcode: _emoticonUrlsByShortcode(),
      target: editEventId != null
          ? ComposerDraftTarget.edit(editEventId)
          : replyEventId != null
          ? ComposerDraftTarget.reply(replyEventId)
          : null,
    );
  }

  Map<String, String> _emoticonUrlsByShortcode() => {
    for (final emoticon in _emoticonsByShortcode.values)
      emoticon.shortcode: emoticon.url,
  };

  void _resetComposer() {
    _isShowingDraft = true;
    try {
      _textController.clear();
    } finally {
      _isShowingDraft = false;
    }
    _canSend = false;
    _replyingToMessage = null;
    _editingMessage = null;
    _editingOriginalText = null;
    _shownDraft = ComposerDraft.empty;
    _unresolvedDraftTargetEventId = null;
    _mentionEntries.clear();
    _emoticonsByShortcode.clear();
    _mentionQuery = null;
  }

  void _resumePendingEdit() {
    _discardPendingVoiceRecording();
    _drafts.controller.resumeEdit();
    _inputFocusNode.requestFocus();
  }

  void _applyDraft(ComposerDraft draft, {ChatMessage? targetMessage}) {
    _loadComposerContent(composerContentOf(draft), draft.htmlText);
    final target = draft.target;
    _unresolvedDraftTargetEventId = null;
    final resolvedTarget = target == null
        ? null
        : targetMessage?.eventId == target.eventId
        ? targetMessage
        : _draftTargetMessage(target.eventId);
    final isEditing = target?.kind == ComposerDraftTargetKind.edit;
    setState(() {
      _mentionQuery = null;
      _replyingToMessage = isEditing ? null : resolvedTarget;
      _editingMessage = isEditing ? resolvedTarget : null;
      _editingOriginalText = isEditing && _unresolvedDraftTargetEventId == null
          ? _editableTextOf(resolvedTarget!)
          : null;
      _canSend =
          !draft.isEmpty ||
          _pendingVoiceRecording != null ||
          (isEditing && resolvedTarget!.hasAttachment);
    });
    if (_unresolvedDraftTargetEventId case final eventId?) {
      unawaited(_fetchDraftTargetPreview(eventId));
    }
  }

  /// Fills the composer the same way for drafts and for message edits.
  void _loadComposerContent(ImportedMessage content, String? formattedBody) {
    _mentionEntries.clear();
    for (final mention in content.mentions) {
      _addMentionEntry(mention.userId, mention.displayName);
    }
    _emoticonsByShortcode.clear();
    _rememberEmoticonsIn(formattedBody);
    _textController.formattedText = content.text;
  }

  FormattedText _editableTextOf(ChatMessage message) {
    final imported = importFormattedBody(message.formattedBody);
    return (imported?.text ?? FormattedText(message.body)).trimmed();
  }

  /// The loaded message with [eventId], or a stand-in that keeps the reply or
  /// edit relation until the real message is known.
  ChatMessage _draftTargetMessage(String eventId) {
    for (final message in _timelineMessages) {
      if (message.eventId == eventId) {
        _unresolvedDraftTargetEventId = null;
        return message;
      }
    }
    _unresolvedDraftTargetEventId = eventId;
    final l10n = context.l10n;
    return ChatMessage(
      id: eventId,
      eventId: eventId,
      senderId: '',
      senderName: l10n.composeDraftTargetSender,
      body: l10n.messageNotLoaded,
      timestamp: DateTime.fromMillisecondsSinceEpoch(0),
      isMe: false,
    );
  }

  Future<void> _fetchDraftTargetPreview(String eventId) async {
    ThreadEventPreview? preview;
    try {
      preview = await Hub.roomEventPreview(widget.roomId, eventId);
    } on HubException {
      return;
    }
    if (!mounted ||
        preview == null ||
        _unresolvedDraftTargetEventId != eventId) {
      return;
    }
    final l10n = context.l10n;
    _replaceDraftTarget(
      ChatMessage(
        id: eventId,
        eventId: eventId,
        senderId: preview.senderId,
        senderName: preview.senderName,
        body: preview.preview.describe(l10n),
        timestamp: preview.timestamp,
        isMe: false,
      ),
      isResolved: false,
    );
  }

  /// Swaps the stand-in of a restored draft's target for the timeline's
  /// message once it has been loaded.
  void _resolveDraftTargetFromTimeline() {
    final eventId = _unresolvedDraftTargetEventId;
    if (eventId == null) {
      return;
    }
    for (final message in _timelineMessages) {
      if (message.eventId == eventId) {
        _replaceDraftTarget(message, isResolved: true);
        return;
      }
    }
  }

  void _replaceDraftTarget(ChatMessage message, {required bool isResolved}) {
    setState(() {
      if (_replyingToMessage?.eventId == message.eventId) {
        _replyingToMessage = message;
      } else if (_editingMessage?.eventId == message.eventId) {
        _editingMessage = message;
        if (isResolved) {
          _editingOriginalText = _editableTextOf(message);
        }
      }
      if (isResolved) {
        _unresolvedDraftTargetEventId = null;
      }
    });
  }

  void _updateMentionQuery() {
    final text = _textController.text;
    final selection = _textController.selection;
    if (!selection.isValid || !selection.isCollapsed) {
      _setMentionQuery(null);
      return;
    }
    final cursor = selection.baseOffset;
    if (cursor < 0 || cursor > text.length) {
      _setMentionQuery(null);
      return;
    }
    final beforeCursor = text.substring(0, cursor);
    final atIndex = beforeCursor.lastIndexOf('@');
    if (atIndex < 0) {
      _setMentionQuery(null);
      return;
    }
    if (atIndex > 0) {
      final prevChar = text[atIndex - 1];
      if (prevChar != ' ' && prevChar != '\n' && prevChar != '\t') {
        _setMentionQuery(null);
        return;
      }
    }
    final query = text.substring(atIndex + 1, cursor);
    if (query.contains(RegExp(r'\s'))) {
      _setMentionQuery(null);
      return;
    }
    _requestRoomMembers();
    _setMentionQuery(query);
  }

  void _requestRoomMembersForReadReceipts() {
    if (_roomMembersRequested ||
        !_messages.any((message) => message.readReceiptUserIds.isNotEmpty)) {
      return;
    }
    _requestRoomMembers();
  }

  Future<void> _requestRoomMembers() async {
    if (_roomMembersRequested) {
      return;
    }
    _roomMembersRequested = true;
    final roomId = widget.roomId;
    try {
      final members = (await Hub.roomMembers(roomId)).members;
      if (!mounted || roomId != widget.roomId) {
        return;
      }
      setState(() {
        _roomMembers = members;
        _roomMembersLoaded = true;
        _roomMembersRevision++;
      });
    } on HubException {
      // Read receipts and mentions degrade gracefully without members.
    }
  }

  /// Sends what the composer shows and clears it. The draft controller keeps
  /// the content until the message is queued, and takes it back when that
  /// fails, whether or not this page is still open.
  Future<void> _sendComposerContent(
    Future<void> Function() command,
    String failureMessage,
  ) async {
    _reportComposerChange();
    _typingNotices.stop();
    final send = _drafts.controller.beginSend();
    try {
      await command();
    } on HubException catch (error) {
      send.failed();
      if (!mounted) return;
      showHubErrorSnackBar(context, failureMessage, error);
      return;
    }
    send.succeeded();
  }

  /// Runs a fire-and-forget hub command. Its failure is only reported when
  /// the user asked for more error messages: sends show a failed local echo,
  /// and votes, edits, or ended polls visibly stay as they were.
  Future<void> _runRoomCommand(
    Future<void> Function() command,
    String failureMessage,
  ) async {
    try {
      await command();
    } on HubException catch (error) {
      if (!mounted) return;
      showHubErrorSnackBar(context, failureMessage, error);
    }
  }

  Map<String, List<_ReadReceiptUser>> _readReceiptsByMessageId() {
    if (_readReceiptsMessageRevision == _messageDataRevision &&
        _readReceiptsMembersRevision == _roomMembersRevision) {
      return _cachedReadReceiptsByMessageId;
    }

    final membersByUserId = {
      for (final member in _roomMembers) member.userId: member,
    };
    final latestOwnMessageIdByReader = <String, String>{};
    String? latestOwnMessageId;
    for (final message in _messages) {
      if (message.isMe && !message.isSystem && message.eventId != null) {
        latestOwnMessageId = message.id;
      }
      if (latestOwnMessageId == null) {
        continue;
      }
      for (final userId in message.readReceiptUserIds) {
        latestOwnMessageIdByReader[userId] = latestOwnMessageId;
      }
    }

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
            ),
          );
    }
    for (final readers in receiptsByMessageId.values) {
      readers.sort((a, b) => a.displayName.compareTo(b.displayName));
    }

    _readReceiptsMessageRevision = _messageDataRevision;
    _readReceiptsMembersRevision = _roomMembersRevision;
    _cachedReadReceiptsByMessageId = receiptsByMessageId;
    return receiptsByMessageId;
  }

  void _setMentionQuery(String? query) {
    if (query == _mentionQuery) {
      return;
    }
    setState(() {
      _mentionQuery = query;
    });
  }

  List<RoomMember> get _filteredMentionSuggestions {
    final query = _mentionQuery;
    if (query == null || !_roomMembersLoaded) {
      return const [];
    }
    final lowerQuery = query.toLowerCase();
    return _roomMembers
        .where((member) {
          if (member.isCurrentUser) return false;
          return member.displayName.toLowerCase().contains(lowerQuery) ||
              member.userId.toLowerCase().contains(lowerQuery);
        })
        .take(5)
        .toList();
  }

  void _selectMention(RoomMember member) {
    final text = _textController.text;
    final selection = _textController.selection;
    if (!selection.isValid || !selection.isCollapsed) {
      return;
    }
    final cursor = selection.baseOffset;
    final beforeCursor = text.substring(0, cursor);
    final atIndex = beforeCursor.lastIndexOf('@');
    if (atIndex < 0) {
      return;
    }
    final displayName = member.displayName.isNotEmpty
        ? member.displayName
        : member.userId;
    final replacement = '@$displayName ';
    final newText =
        text.substring(0, atIndex) + replacement + text.substring(cursor);
    _textController.text = newText;
    _textController.selection = TextSelection.collapsed(
      offset: atIndex + replacement.length,
    );
    _addMentionEntry(member.userId, displayName);
    _setMentionQuery(null);
  }

  void _onMentionMessage(ChatMessage message) {
    final displayName = message.senderName.isNotEmpty
        ? message.senderName
        : message.senderId;
    final text = _textController.text;
    final selection = _textController.selection;
    final cursor = selection.isValid && selection.isCollapsed
        ? selection.baseOffset
        : text.length;
    final prefix =
        (cursor > 0 && text[cursor - 1] != ' ' && text[cursor - 1] != '\n')
        ? ' '
        : '';
    final insertion = '$prefix@$displayName ';
    final newText =
        text.substring(0, cursor) + insertion + text.substring(cursor);
    _textController.text = newText;
    final newCursor = cursor + insertion.length;
    _textController.selection = TextSelection.collapsed(offset: newCursor);
    _addMentionEntry(message.senderId, displayName);
    _setMentionQuery(null);
    _inputFocusNode.requestFocus();
  }

  void _addMentionEntry(String userId, String displayName) {
    for (final entry in _mentionEntries) {
      if (entry.userId == userId) {
        return;
      }
    }
    _mentionEntries.add(
      MentionTarget(userId: userId, displayName: displayName),
    );
    _reportComposerChange();
  }

  Future<void> _applyFormatAction(FormatAction action) {
    return applyFormatAction(
      context,
      _textController,
      action,
      focusNode: _inputFocusNode,
    );
  }

  ComposedMessage _composeMessage() {
    return composeMessage(
      _textController.formattedText,
      mentions: _mentionEntries,
      emoticonUrlsByShortcode: _emoticonUrlsByShortcode(),
      markdown: AppSettingsScope.of(context).treatMessagesAsMarkdown,
    );
  }

  Future<void> _deleteFileIfExists(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }

  @override
  void focusComposer() {
    if (_canFocusComposer) {
      _inputFocusNode.requestFocus();
    }
  }

  bool get _canFocusComposer =>
      !_selection.isActive && _inputFocusNode.context != null;

  @override
  void searchMessages() => unawaited(_openMessageSearch());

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
  };

  Future<void> _openMessageSearch() async {
    final message = await Navigator.of(context).push<ChatMessage>(
      MaterialPageRoute(
        builder: (context) => RoomMessageSearchPage(
          roomId: widget.roomId,
          prepareResult: _prepareSearchResult,
          discardPreparedResult: _discardPreparedSearchFocus,
        ),
      ),
    );
    final preparedFocus = _preparedSearchFocus;
    _preparedSearchFocus = null;
    _searchFocusGeneration++;
    if (!mounted) {
      preparedFocus?.timeline.dispose();
      return;
    }
    focusComposer();
    final eventId = message?.eventId;
    if (preparedFocus != null && preparedFocus.eventId == eventId) {
      _focusRequestGeneration++;
      _showOpenedFocusedTimeline(
        preparedFocus.timeline,
        preparedFocus.opening,
        preparedFocus.eventId,
      );
      return;
    }
    preparedFocus?.timeline.dispose();
    if (message == null) {
      return;
    }
    if (eventId != null) {
      _jumpToEvent(eventId);
      return;
    }
    // Search runs over the live timeline, so results without an event id
    // (local echoes) can only be found there.
    _returnToLive();
    _scrollToJump(_PendingJump.message(message.id));
  }

  /// Checks a search result while the search page is still open, so one that
  /// cannot be shown is reported there instead of after the page is gone. A
  /// result the live timeline no longer holds, e.g. one deleted since, is
  /// loaded into a focused timeline right away and shown once the page
  /// closes.
  Future<bool> _prepareSearchResult(ChatMessage message) async {
    _discardPreparedSearchFocus();
    final generation = _searchFocusGeneration;
    final eventId = message.eventId;
    final liveMessages = _liveTimeline.readMessages() ?? const <ChatMessage>[];
    if (eventId == null) {
      return liveMessages.any((loaded) => loaded.id == message.id);
    }
    if (_hasMessageWithEventId(eventId) ||
        liveMessages.any((loaded) => loaded.eventId == eventId)) {
      return true;
    }

    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      return false;
    }
    final loaded = timeline.readMessages();
    final isShown =
        opening.threadRootEventId != null ||
        loaded == null ||
        loaded.any((message) => message.eventId == eventId);
    if (!mounted || generation != _searchFocusGeneration || !isShown) {
      timeline.dispose();
      return false;
    }
    _preparedSearchFocus = _PreparedFocus(eventId, timeline, opening);
    return true;
  }

  void _discardPreparedSearchFocus() {
    _searchFocusGeneration++;
    _preparedSearchFocus?.timeline.dispose();
    _preparedSearchFocus = null;
  }

  /// Shows the message with [eventId] and briefly highlights it.
  ///
  /// A message loaded in the shown timeline, or in the live one behind a
  /// focused timeline, is scrolled to without any request. Any other is
  /// loaded together with its surroundings into a focused timeline: a single
  /// `/context` request however old the message is.
  void _jumpToEvent(String eventId) {
    _focusRequestGeneration++;
    if (_hasMessageWithEventId(eventId)) {
      _scrollToJump(_PendingJump.event(eventId));
      return;
    }
    if (_timelineMessages.any(
      (message) => message.eventId == eventId && message.isDeleted,
    )) {
      return;
    }
    final liveMessages = _isFocused ? _liveTimeline.readMessages() : null;
    if (liveMessages?.any((message) => message.eventId == eventId) ?? false) {
      _returnToLive(jump: _PendingJump.event(eventId, animate: false));
      return;
    }
    unawaited(_openFocusedTimeline(eventId));
  }

  Future<void> _openFocusedTimeline(String eventId) async {
    final generation = _focusRequestGeneration;
    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
      focusedEventId: eventId,
    );
    final FocusedTimelineOpening opening;
    try {
      opening = await timeline.open();
    } on HubException {
      timeline.dispose();
      if (mounted && generation == _focusRequestGeneration) {
        // A deliberate tap that did nothing needs an answer, but the cause
        // (offline, no access, deleted) is not actionable here.
        showErrorSnackBar(
          context,
          context.l10n.chatRoomJumpTargetUnavailable,
          kind: ErrorVisibility.essential,
        );
      }
      return;
    }
    if (!mounted || generation != _focusRequestGeneration) {
      timeline.dispose();
      return;
    }
    _showOpenedFocusedTimeline(timeline, opening, eventId);
  }

  /// Shows a focused timeline that has finished opening, or, when its event
  /// turned out to be in a thread, that thread.
  void _showOpenedFocusedTimeline(
    ChatTimelineSource timeline,
    FocusedTimelineOpening opening,
    String eventId,
  ) {
    if (opening.threadRootEventId case final threadRootEventId?) {
      timeline.dispose();
      _openThread(threadRootEventId, jumpToEventId: eventId);
      return;
    }
    _showFocusedTimeline(timeline, _PendingJump.event(eventId, animate: false));
  }

  void _scrollToJump(_PendingJump jump) {
    _pendingJump = jump;
    _scrollToPendingJump();
  }

  void _scrollToPendingJump() {
    final jump = _pendingJump;
    if (jump == null) {
      return;
    }
    final message = _messages.where(jump.matches).firstOrNull;
    if (message == null) {
      return;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _pendingJump != jump) {
        return;
      }

      final didScroll =
          _messageListKey.currentState?.scrollToMessage(
            message.id,
            animate: jump.animate,
          ) ??
          false;
      if (didScroll) {
        _pendingJump = null;
      }
    });
  }

  void _attachTimeline() {
    final timeline = widget.timelineFactory(
      widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _liveTimeline = timeline;
    _liveTimelineChangesSubscription = timeline.changes.listen((_) {
      if (mounted && identical(timeline, _timeline)) {
        _refreshMessagesFromSnapshot();
      }
    });
    _resetPagination(hasMoreNewerMessages: false);
    _showMessagesOf(timeline);

    // The pinned banner belongs to the room; a thread view could not jump to
    // most of its messages.
    if (!_isThread) {
      unawaited(_loadPinnedMessages());
    }
    unawaited(
      timeline.open().then(
        (_) {
          if (mounted && identical(timeline, _timeline)) {
            _refreshMessagesFromSnapshot();
          }
        },
        onError: (Object error) {
          if (mounted && identical(timeline, _liveTimeline)) {
            setState(() => _hasTimelineOpenFailed = true);
            showErrorSnackBar(
              context,
              context.l10n.chatRoomOpenTimelineFailed,
              details: '$error',
              kind: ErrorVisibility.background,
            );
          }
        },
      ),
    );
  }

  /// Swaps the list over to [timeline]'s messages, which have nothing in
  /// common with the ones shown before.
  void _showMessagesOf(
    ChatTimelineSource timeline, {
    bool jumpToBottom = false,
  }) {
    // The old offset means nothing for the new messages, and out of range
    // for a shorter list it would make the list bounce back.
    if (_scrollController.hasClients) {
      _scrollController.jumpTo(_scrollController.position.minScrollExtent);
    }
    final messages = timeline.readMessages();
    if (messages != null) {
      _applyMessagesSnapshot(messages, jumpToBottom: jumpToBottom);
    } else if (!_isLoading) {
      setState(() {
        _messages = [];
        _timelineMessages = [];
        _messageExtentRevision++;
        _messageDataRevision++;
        _isLoading = true;
      });
    }
  }

  void _showFocusedTimeline(ChatTimelineSource timeline, _PendingJump jump) {
    _detachFocusedTimeline();
    _focusedTimeline = timeline;
    _focusedTimelineChangesSubscription = timeline.changes.listen((_) {
      if (mounted && identical(timeline, _timeline)) {
        _refreshMessagesFromSnapshot();
      }
    });
    _resetPagination(hasMoreNewerMessages: true);
    _pendingJump = jump;
    _showMessagesOf(timeline);
    _updateJumpToBottomButtonVisibility();
  }

  /// Drops the focused timeline, if any, and shows the live one again, at
  /// the newest message unless [jump] says where. A focused timeline still
  /// loading is abandoned too.
  void _returnToLive({_PendingJump? jump}) {
    _focusRequestGeneration++;
    if (!_isFocused) {
      return;
    }
    _detachFocusedTimeline();
    _resetPagination(hasMoreNewerMessages: false);
    _pendingJump = jump;
    _showMessagesOf(_liveTimeline, jumpToBottom: jump == null);
    _updateJumpToBottomButtonVisibility();
  }

  void _detachFocusedTimeline() {
    _focusedTimelineChangesSubscription?.cancel();
    _focusedTimelineChangesSubscription = null;
    _focusedTimeline?.dispose();
    _focusedTimeline = null;
  }

  /// Pagination results of the previous timeline are dropped once it is no
  /// longer shown, so its in-flight state would otherwise block loading.
  void _resetPagination({required bool hasMoreNewerMessages}) {
    _clearPreviousMessagesLoadFailure();
    _isLoadingPreviousMessages = false;
    _queuedPreviousMessagesLoad = false;
    _hasMorePreviousMessages = true;
    _isFillingPreviousMessagesBacklog = false;
    _viewportFillPreviousMessagesPageCount = 0;
    _previousMessagesTargetBacklog = _initialPreviousMessagesTargetBacklog;
    _isBackfillingMissingReplies = false;
    _missingReplyEventIds.clear();
    _missingReplyBackfillPagesRequested = 0;
    _hasMoreNewerMessages = hasMoreNewerMessages;
    _isLoadingNewerMessages = false;
    _newerMessagesBackoff.reset();
  }

  void _reopenTimeline() {
    setState(() => _hasTimelineOpenFailed = false);
    _detachTimeline();
    _attachTimeline();
  }

  void _onSyncStatus(SyncStatus status) {
    final recovered =
        status.state == SyncState.idle && _lastSyncState != SyncState.idle;
    _lastSyncState = status.state;
    if (!recovered || !mounted) {
      return;
    }
    if (_hasTimelineOpenFailed) {
      _reopenTimeline();
    }
    if (_previousMessagesBackoff.hasFailed) {
      _previousMessagesBackoff.reset();
      _resumePreviousMessagesPrefetch();
    }
  }

  Future<void> _loadPinnedMessages() async {
    final roomId = widget.roomId;
    try {
      final pinned = await Hub.pinnedMessages(roomId);
      // A live update may already have delivered a newer list.
      if (mounted && roomId == widget.roomId && _pinnedMessages == null) {
        _applyPinnedMessages(pinned);
      }
    } on HubException {
      // The banner appears with the next `pinned_messages` event instead.
    }
  }

  void _applyPinnedMessages(PinnedMessages pinned) {
    setState(() {
      _pinnedMessages = pinned;
      _pinnedBannerSelection = _pinnedBannerSelection.update(
        pinned.newestFirst.map((pinned) => pinned.eventId).toList(),
      );
    });
  }

  void _showNextPinnedMessage() {
    final selection = _pinnedBannerSelection.next();
    setState(() => _pinnedBannerSelection = selection);
    final eventId = selection.selectedEventId;
    if (eventId != null) {
      _jumpToPinnedMessage(eventId);
    }
  }

  void _jumpToPinnedMessage(String eventId) => _jumpToEvent(eventId);

  Future<void> _openPinnedMessages() async {
    final pinned = _pinnedMessages;
    if (pinned == null) {
      return;
    }
    final eventId = await Navigator.of(context).push<String>(
      MaterialPageRoute(
        builder: (context) => _PinnedMessagesPage(
          roomId: widget.roomId,
          initialPinnedMessages: pinned,
        ),
      ),
    );
    if (!mounted || eventId == null) {
      return;
    }
    final index = _pinnedBannerSelection.eventIds.indexOf(eventId);
    if (index >= 0) {
      setState(() {
        _pinnedBannerSelection = _pinnedBannerSelection.select(index);
      });
    }
    _jumpToPinnedMessage(eventId);
  }

  void _detachTimeline() {
    _focusRequestGeneration++;
    _detachFocusedTimeline();
    _liveTimelineChangesSubscription.cancel();
    _liveTimeline.dispose();
  }

  void _refreshMessagesFromSnapshot() {
    final messages = _timeline.readMessages();
    if (messages != null) {
      _applyMessagesSnapshot(messages);
    }
  }

  /// Swaps in a freshly pulled snapshot. Because unchanged messages keep their
  /// object identity, the kind of change can be classified cheaply and the
  /// same follow-up behaviour as the old per-diff handlers is preserved.
  void _applyMessagesSnapshot(
    List<ChatMessage> timelineMessages, {
    bool jumpToBottom = false,
  }) {
    final previousTimelineMessages = _timelineMessages;
    _timelineMessages = timelineMessages;
    final messages = _showDeletedMessages
        ? timelineMessages
        : timelineMessages.where((message) => !message.isDeleted).toList();
    final change = _classifyMessageListChange(_messages, messages);
    if (change == _MessageListChange.unchanged && !_isLoading) {
      // Only hidden deleted messages changed, yet replies and the draft may
      // point at them.
      if (!_isSameMessageList(previousTimelineMessages, timelineMessages)) {
        setState(() => _messageDataRevision++);
        _resolveDraftTargetFromTimeline();
        _resolveMissingReplyBackfillTargets();
      }
      return;
    }

    // A focused timeline only grows at the bottom by paginating forwards,
    // which must not carry the user along.
    final shouldJumpToBottom =
        jumpToBottom ||
        _isLoading ||
        (!_isFocused && change == _MessageListChange.append && _isNearBottom);
    setState(() {
      _messages = messages;
      _messageDataRevision++;
      // Older insertions keep every newer message in place; the list detects
      // the unchanged suffix itself and keeps its measurements.
      if (change != _MessageListChange.olderInserted) {
        _messageExtentRevision++;
      }
      _isLoading = false;
    });
    _selection.syncWith(messages);
    _resolveDraftTargetFromTimeline();
    _resolveMissingReplyBackfillTargets();
    _requestRoomMembersForReadReceipts();
    _markLatestLoadedMessageAsRead();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      if (shouldJumpToBottom) {
        _jumpToBottom();
      }
      _scrollToPendingJump();
      _loadPreviousMessagesIfViewportUnderfilled();
      _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
      _onFocusedTimelineScroll();
    });
  }

  static bool _isSameMessageList(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    if (previous.length != next.length) {
      return false;
    }
    for (var index = 0; index < next.length; index++) {
      if (!identical(previous[index], next[index])) {
        return false;
      }
    }
    return true;
  }

  static _MessageListChange _classifyMessageListChange(
    List<ChatMessage> previous,
    List<ChatMessage> next,
  ) {
    if (next.length < previous.length) {
      return _MessageListChange.other;
    }

    var retained = 0;
    for (final message in next) {
      if (retained < previous.length &&
          identical(message, previous[retained])) {
        retained++;
      }
    }
    if (retained != previous.length) {
      return _MessageListChange.other;
    }
    if (next.length == previous.length) {
      return _MessageListChange.unchanged;
    }
    if (previous.isNotEmpty && identical(previous.last, next.last)) {
      return _MessageListChange.olderInserted;
    }
    return _MessageListChange.append;
  }

  void _onPreviousMessagesLoaded(
    ChatTimelineSource timeline, {
    required bool success,
    required bool reachedStart,
    Object? error,
  }) {
    if (!mounted || !identical(timeline, _timeline)) {
      return;
    }

    final shouldContinueBacklogFill =
        success &&
        !reachedStart &&
        (_queuedPreviousMessagesLoad || _isFillingPreviousMessagesBacklog);
    final shouldContinueMissingReplyBackfill =
        success && !reachedStart && _isBackfillingMissingReplies;
    _queuedPreviousMessagesLoad = false;

    if (success) {
      _clearPreviousMessagesLoadFailure();
    } else {
      _schedulePreviousMessagesRetry();
    }
    setState(() {
      _isLoadingPreviousMessages = false;
      _hasPreviousMessagesLoadFailed = !success;
      if (success && reachedStart) {
        _hasMorePreviousMessages = false;
        _isFillingPreviousMessagesBacklog = false;
        _isBackfillingMissingReplies = false;
      }
    });
    if (success) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _loadPreviousMessagesIfViewportUnderfilled();
          if (shouldContinueBacklogFill) {
            _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
          }
          if (shouldContinueMissingReplyBackfill) {
            _continueMissingReplyBackfill();
          }
        }
      });
      return;
    }

    _isFillingPreviousMessagesBacklog = false;
    _isBackfillingMissingReplies = false;
    showHubErrorSnackBar(
      context,
      context.l10n.chatRoomLoadPreviousFailed,
      asHubException(error ?? 'Unknown error'),
      kind: ErrorVisibility.background,
    );
  }

  /// Holds back automatic pagination after a failure and resumes it once the
  /// backoff expires, unless sync recovers first.
  void _schedulePreviousMessagesRetry() {
    final retryDelay = _previousMessagesBackoff.recordFailure();
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = Timer(
      retryDelay,
      _resumePreviousMessagesPrefetch,
    );
  }

  void _clearPreviousMessagesLoadFailure() {
    _previousMessagesBackoff.reset();
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = null;
    _hasPreviousMessagesLoadFailed = false;
  }

  void _resumePreviousMessagesPrefetch() {
    _previousMessagesRetryTimer?.cancel();
    _previousMessagesRetryTimer = null;
    if (!mounted) {
      return;
    }
    _loadPreviousMessagesIfViewportUnderfilled();
    _ensurePreviousMessagesBacklog(fillToHighWatermark: true);
  }

  void _retryPreviousMessages() {
    _isFillingPreviousMessagesBacklog = true;
    _loadPreviousMessages(userInitiated: true);
  }

  bool get _canLoadPreviousMessagesAutomatically =>
      _previousMessagesBackoff.allowsAutomaticLoad;

  void _onScroll() {
    _updateJumpToBottomButtonVisibility();
    _onFocusedTimelineScroll();

    if (!_scrollController.hasClients ||
        _isLoading ||
        !_hasMorePreviousMessages) {
      return;
    }

    final position = _scrollController.position;
    if (position.maxScrollExtent <= 0) {
      return;
    }

    if (_isAtHistoryBoundary) {
      _growPreviousMessagesTargetBacklog();
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport();
    if (estimatedMessagesBeforeViewport == null ||
        estimatedMessagesBeforeViewport < _previousMessagesTargetBacklog) {
      _isFillingPreviousMessagesBacklog = true;
      _loadPreviousMessages(queueIfBusy: true);
    }
  }

  /// A focused timeline gets no new messages from sync: it loads newer pages
  /// ahead of the user and, once it has caught up and they scrolled down to
  /// the newest message, gives way to the live timeline, which looks the
  /// same there.
  void _onFocusedTimelineScroll() {
    if (!_isFocused || !_scrollController.hasClients || _isLoading) {
      return;
    }
    final position = _scrollController.position;
    final distanceToNewest = position.pixels - position.minScrollExtent;
    if (_hasMoreNewerMessages) {
      if (distanceToNewest <=
          position.viewportDimension * _newerMessagesPrefetchViewportFraction) {
        _loadNewerMessages();
      }
      return;
    }
    if (distanceToNewest <= 1 &&
        position.userScrollDirection != ScrollDirection.idle) {
      _returnToLive();
    }
  }

  void _loadNewerMessages() {
    if (_isLoadingNewerMessages ||
        !_hasMoreNewerMessages ||
        !_newerMessagesBackoff.allowsAutomaticLoad) {
      return;
    }
    _isLoadingNewerMessages = true;
    final timeline = _timeline;
    unawaited(
      timeline
          .loadNext(_newerMessagesPageSize)
          .then(
            (reachedEnd) {
              if (!mounted || !identical(timeline, _timeline)) {
                return;
              }
              _isLoadingNewerMessages = false;
              _hasMoreNewerMessages = !reachedEnd;
              _newerMessagesBackoff.reset();
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted) {
                  _onFocusedTimelineScroll();
                }
              });
            },
            onError: (Object error) {
              if (!mounted || !identical(timeline, _timeline)) {
                return;
              }
              _isLoadingNewerMessages = false;
              _newerMessagesBackoff.recordFailure();
              showHubErrorSnackBar(
                context,
                context.l10n.chatRoomLoadNewerFailed,
                asHubException(error),
                kind: ErrorVisibility.background,
              );
            },
          ),
    );
  }

  void _loadPreviousMessages({
    bool queueIfBusy = false,
    bool userInitiated = false,
  }) {
    if (!userInitiated && !_canLoadPreviousMessagesAutomatically) {
      return;
    }

    if (_isLoadingPreviousMessages) {
      if (queueIfBusy) {
        _queuedPreviousMessagesLoad = true;
      }
      return;
    }

    if (!_hasMorePreviousMessages) {
      return;
    }

    setState(() {
      _isLoadingPreviousMessages = true;
    });
    final timeline = _timeline;
    unawaited(
      timeline
          .loadPrevious(_previousMessagesPageSize)
          .then(
            (reachedStart) => _onPreviousMessagesLoaded(
              timeline,
              success: true,
              reachedStart: reachedStart,
            ),
            onError: (Object error) => _onPreviousMessagesLoaded(
              timeline,
              success: false,
              reachedStart: false,
              error: error,
            ),
          ),
    );
  }

  void _requestMissingReplyMessages(
    Set<String> eventIds, {
    bool resetBackfillBudget = false,
  }) {
    final unresolvedEventIds = eventIds
        .where((eventId) => !_timelineHasMessageWithEventId(eventId))
        .toSet();
    if (unresolvedEventIds.isEmpty) {
      return;
    }

    if (resetBackfillBudget || !_isBackfillingMissingReplies) {
      _missingReplyBackfillPagesRequested = 0;
    }
    _missingReplyEventIds.addAll(unresolvedEventIds);
    _isBackfillingMissingReplies = true;
    _continueMissingReplyBackfill();
  }

  void _continueMissingReplyBackfill() {
    _resolveMissingReplyBackfillTargets();
    if (!_isBackfillingMissingReplies ||
        !_canLoadPreviousMessagesAutomatically) {
      return;
    }

    if (_isLoadingPreviousMessages) {
      _queuedPreviousMessagesLoad = true;
      return;
    }

    _missingReplyBackfillPagesRequested++;
    _loadPreviousMessages(queueIfBusy: true);
  }

  void _resolveMissingReplyBackfillTargets() {
    _missingReplyEventIds.removeWhere(_timelineHasMessageWithEventId);
    if (_missingReplyEventIds.isEmpty) {
      _isBackfillingMissingReplies = false;
      _missingReplyBackfillPagesRequested = 0;
      return;
    }

    if (!_hasMorePreviousMessages ||
        _missingReplyBackfillPagesRequested >= _missingReplyBackfillPageLimit) {
      _isBackfillingMissingReplies = false;
    }
  }

  bool _hasMessageWithEventId(String eventId) {
    return _messages.any((message) => message.eventId == eventId);
  }

  bool _timelineHasMessageWithEventId(String eventId) {
    return _timelineMessages.any((message) => message.eventId == eventId);
  }

  int get _previousMessagesPageSize {
    if (_previousMessagesTargetBacklog >= 512) {
      return _expandedPreviousMessagesPageSize;
    }

    return _defaultPreviousMessagesPageSize;
  }

  void _ensurePreviousMessagesBacklog({required bool fillToHighWatermark}) {
    if (!_scrollController.hasClients ||
        _isLoading ||
        !_hasMorePreviousMessages) {
      return;
    }

    final estimatedMessagesBeforeViewport =
        _estimatedPreviousMessagesBeforeViewport();
    if (estimatedMessagesBeforeViewport == null) {
      return;
    }

    final targetBacklog = fillToHighWatermark
        ? _previousMessagesTargetBacklog *
              _previousMessagesHighWatermarkMultiplier
        : _previousMessagesTargetBacklog.toDouble();
    if (estimatedMessagesBeforeViewport >= targetBacklog) {
      if (fillToHighWatermark) {
        _isFillingPreviousMessagesBacklog = false;
      }
      return;
    }

    _isFillingPreviousMessagesBacklog = true;
    _loadPreviousMessages(queueIfBusy: true);
  }

  double? _estimatedPreviousMessagesBeforeViewport() {
    if (!_scrollController.hasClients || _messages.isEmpty) {
      return null;
    }

    final position = _scrollController.position;
    final scrollableExtent =
        position.maxScrollExtent - position.minScrollExtent;
    if (scrollableExtent <= 0) {
      return 0;
    }

    final averageMessageExtent = scrollableExtent / _messages.length;
    if (averageMessageExtent <= 0) {
      return null;
    }

    final distanceToHistoryBoundary =
        position.maxScrollExtent - position.pixels;
    return distanceToHistoryBoundary.clamp(0, double.infinity) /
        averageMessageExtent;
  }

  bool get _isAtHistoryBoundary {
    if (!_scrollController.hasClients) {
      return false;
    }

    final position = _scrollController.position;
    final boundaryThreshold =
        position.viewportDimension * _historyBoundaryViewportFraction;
    return position.maxScrollExtent - position.pixels <= boundaryThreshold;
  }

  void _growPreviousMessagesTargetBacklog() {
    if (_previousMessagesTargetBacklog >= _maxPreviousMessagesTargetBacklog) {
      return;
    }

    final now = DateTime.now();
    final lastGrowthAt = _lastPreviousMessagesBacklogGrowthAt;
    if (lastGrowthAt != null &&
        now.difference(lastGrowthAt) < _previousMessagesBacklogGrowthCooldown) {
      return;
    }

    _lastPreviousMessagesBacklogGrowthAt = now;
    _previousMessagesTargetBacklog = (_previousMessagesTargetBacklog * 2).clamp(
      _initialPreviousMessagesTargetBacklog,
      _maxPreviousMessagesTargetBacklog,
    );
  }

  void _loadPreviousMessagesIfViewportUnderfilled() {
    if (!_scrollController.hasClients ||
        _isLoading ||
        _isLoadingPreviousMessages ||
        !_hasMorePreviousMessages ||
        !_canLoadPreviousMessagesAutomatically ||
        _viewportFillPreviousMessagesPageCount >=
            _viewportFillPreviousMessagesPageLimit) {
      return;
    }

    if (_scrollController.position.maxScrollExtent > 0) {
      return;
    }

    _viewportFillPreviousMessagesPageCount++;
    _loadPreviousMessages(queueIfBusy: true);
  }

  bool get _isNearBottom {
    if (!_scrollController.hasClients) {
      return true;
    }

    final position = _scrollController.position;
    return position.pixels <= position.minScrollExtent + 80;
  }

  void _updateJumpToBottomButtonVisibility() {
    final shouldShow = _shouldShowJumpToBottomButton;
    if (shouldShow == _showJumpToBottomButton) {
      return;
    }

    setState(() {
      _showJumpToBottomButton = shouldShow;
    });
  }

  /// Always shown on a focused timeline, where it leads back to the latest
  /// messages even from the bottom of the loaded ones.
  bool get _shouldShowJumpToBottomButton {
    if (_isFocused) {
      return true;
    }
    if (!_scrollController.hasClients || _isLoading) {
      return false;
    }

    final position = _scrollController.position;
    final threshold =
        position.viewportDimension * _jumpToBottomButtonViewportThreshold;
    return position.pixels - position.minScrollExtent > threshold;
  }

  bool _isReactionTogglePending(String eventId, String key) {
    return _pendingReactionToggles[eventId]?.contains(key.trim()) ?? false;
  }

  void _toggleMessageReaction(String eventId, String key, {String? shortcode}) {
    final reactionKey = key.trim();
    if (reactionKey.isEmpty || _isReactionTogglePending(eventId, reactionKey)) {
      return;
    }

    setState(() {
      _pendingReactionToggles
          .putIfAbsent(eventId, () => <String>{})
          .add(reactionKey);
      _messageInteractionRevision++;
    });
    unawaited(_toggleReactionOnHub(eventId, reactionKey, shortcode));
  }

  Future<void> _toggleReactionOnHub(
    String eventId,
    String reactionKey,
    String? shortcode,
  ) async {
    HubException? error;
    try {
      await Hub.toggleReaction(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        focusedEventId: _focusedTimeline?.focusedEventId,
        eventId: eventId,
        key: reactionKey,
        shortcode: shortcode,
      );
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    if (_removePendingReactionToggle(eventId, reactionKey)) {
      setState(() {
        _messageInteractionRevision++;
      });
    }
    if (error != null) {
      showHubErrorSnackBar(context, context.l10n.chatRoomReactionFailed, error);
    }
  }

  bool _removePendingReactionToggle(String eventId, String key) {
    final pendingKeys = _pendingReactionToggles[eventId];
    if (pendingKeys == null) {
      return false;
    }

    final removed = pendingKeys.remove(key.trim());
    if (pendingKeys.isEmpty) {
      _pendingReactionToggles.remove(eventId);
    }
    return removed;
  }

  void _votePoll(String pollEventId, String answerId) {
    unawaited(
      _runRoomCommand(
        () => Hub.sendPollVote(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
          pollEventId: pollEventId,
          answerId: answerId,
        ),
        context.l10n.chatRoomVoteFailed,
      ),
    );
  }

  Future<void> _confirmEndPoll(String pollEventId) async {
    final shouldEnd = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.chatRoomEndPollTitle),
        content: Text(context.l10n.chatRoomEndPollMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.chatRoomEndPoll),
          ),
        ],
      ),
    );
    if (!mounted || shouldEnd != true) {
      return;
    }

    unawaited(
      _runRoomCommand(
        () => Hub.endPoll(
          widget.roomId,
          pollEventId,
          threadRootEventId: widget.threadRootEventId,
          focusedEventId: _focusedTimeline?.focusedEventId,
        ),
        context.l10n.chatRoomEndPollFailed,
      ),
    );
  }

  Future<void> _showCreatePollDialog() async {
    final questionController = TextEditingController();
    final answerControllers = [
      TextEditingController(),
      TextEditingController(),
    ];

    var hideResultsUntilClosed = false;
    final poll =
        await showDialog<
          ({String question, List<String> answers, bool hideResultsUntilClosed})
        >(
          context: context,
          builder: (context) => StatefulBuilder(
            builder: (context, setDialogState) {
              final colorScheme = Theme.of(context).colorScheme;
              final l10n = context.l10n;
              return AlertDialog(
                title: Text(l10n.chatRoomCreatePollTitle),
                content: SizedBox(
                  width: 420,
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        TextField(
                          controller: questionController,
                          autofocus: true,
                          decoration: InputDecoration(
                            labelText: l10n.chatRoomPollQuestion,
                          ),
                        ),
                        const SizedBox(height: 16),
                        for (
                          var index = 0;
                          index < answerControllers.length;
                          index++
                        )
                          Padding(
                            padding: const EdgeInsets.only(bottom: 10),
                            child: Row(
                              children: [
                                Expanded(
                                  child: TextField(
                                    controller: answerControllers[index],
                                    decoration: InputDecoration(
                                      labelText: l10n.chatRoomPollOption(
                                        index + 1,
                                      ),
                                    ),
                                  ),
                                ),
                                if (answerControllers.length > 2)
                                  IconButton(
                                    tooltip: l10n.chatRoomPollRemoveOption,
                                    color: colorScheme.error,
                                    icon: const Icon(
                                      Icons.remove_circle_outline,
                                    ),
                                    onPressed: () {
                                      final controller = answerControllers
                                          .removeAt(index);
                                      controller.dispose();
                                      setDialogState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: TextButton.icon(
                            onPressed: answerControllers.length >= 20
                                ? null
                                : () {
                                    answerControllers.add(
                                      TextEditingController(),
                                    );
                                    setDialogState(() {});
                                  },
                            icon: const Icon(Icons.add),
                            label: Text(l10n.chatRoomPollAddOption),
                          ),
                        ),
                        SwitchListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(l10n.chatRoomPollHideResults),
                          subtitle: Text(
                            l10n.chatRoomPollHideResultsDescription,
                          ),
                          value: hideResultsUntilClosed,
                          onChanged: (value) {
                            setDialogState(() {
                              hideResultsUntilClosed = value;
                            });
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(l10n.cancel),
                  ),
                  FilledButton(
                    onPressed: () {
                      final question = questionController.text.trim();
                      final answers = answerControllers
                          .map((controller) => controller.text.trim())
                          .where((answer) => answer.isNotEmpty)
                          .toList();
                      if (question.isEmpty || answers.length < 2) {
                        return;
                      }
                      Navigator.of(context).pop((
                        question: question,
                        answers: answers,
                        hideResultsUntilClosed: hideResultsUntilClosed,
                      ));
                    },
                    child: Text(l10n.chatRoomPollCreate),
                  ),
                ],
              );
            },
          ),
        );

    questionController.dispose();
    for (final controller in answerControllers) {
      controller.dispose();
    }

    if (!mounted || poll == null) {
      return;
    }
    _returnToLive();
    unawaited(
      _runRoomCommand(
        () => Hub.sendPoll(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          question: poll.question,
          answers: poll.answers,
          hideResultsUntilClosed: poll.hideResultsUntilClosed,
        ),
        context.l10n.chatRoomCreatePollFailed,
      ),
    );
  }

  void _submitComposeAction() {
    if (_editingMessage != null) {
      _submitMessageEdit();
      return;
    }

    if (_pendingVoiceRecording != null) {
      unawaited(_sendPendingVoiceRecording());
      return;
    }

    _sendMessage();
  }

  Future<void> _startVoiceRecording() async {
    if (_isRecordingVoice ||
        _editingMessage != null ||
        _textController.text.trim().isNotEmpty ||
        _pendingVoiceRecording != null) {
      return;
    }

    final hasPermission = await _audioRecorder.hasPermission();
    if (!mounted) {
      return;
    }
    if (!hasPermission) {
      showErrorSnackBar(
        context,
        context.l10n.chatRoomMicrophonePermissionRequired,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    try {
      final format = await _preferredVoiceRecordingFormat();
      final tempDir = await getTemporaryDirectory();
      await tempDir.create(recursive: true);
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'voice-$timestamp.${format.extension}';
      final path = '${tempDir.path}/$fileName';
      await _audioRecorder.start(
        RecordConfig(
          encoder: format.encoder,
          bitRate: format.bitRate,
          sampleRate: format.sampleRate,
          numChannels: 1,
          noiseSuppress: true,
          echoCancel: true,
        ),
        path: path,
      );
      if (!mounted) {
        await _audioRecorder.stop();
        unawaited(_deleteFileIfExists(path));
        return;
      }

      setState(() {
        _isRecordingVoice = true;
        _voiceRecordingPath = path;
        _voiceRecordingStopwatch = Stopwatch()..start();
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.chatRoomStartRecordingFailed,
        details: '$error',
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<_VoiceRecordingFormat> _preferredVoiceRecordingFormat() async {
    if (!Platform.isIOS && !Platform.isMacOS) {
      final supportsOpus = await _audioRecorder.isEncoderSupported(
        AudioEncoder.opus,
      );
      if (supportsOpus) {
        return const _VoiceRecordingFormat(
          encoder: AudioEncoder.opus,
          extension: 'ogg',
          mimeType: 'audio/ogg',
          bitRate: 32000,
          sampleRate: 48000,
        );
      }
    }

    return const _VoiceRecordingFormat(
      encoder: AudioEncoder.aacLc,
      extension: 'm4a',
      mimeType: 'audio/mp4',
      bitRate: 64000,
      sampleRate: 44100,
    );
  }

  String _voiceRecordingMimeType(String path) {
    final lowerPath = path.toLowerCase();
    if (lowerPath.endsWith('.ogg') || lowerPath.endsWith('.opus')) {
      return 'audio/ogg';
    }
    return 'audio/mp4';
  }

  Future<void> _finishVoiceRecording({bool discard = false}) async {
    if (!_isRecordingVoice) {
      return;
    }

    final stopwatch = _voiceRecordingStopwatch?..stop();
    final recordedPath = await _audioRecorder.stop();
    final fallbackPath = _voiceRecordingPath;
    final path = recordedPath ?? fallbackPath;
    if (!mounted) {
      if (path != null) {
        unawaited(_deleteFileIfExists(path));
      }
      return;
    }

    setState(() {
      _isRecordingVoice = false;
      _voiceRecordingPath = null;
      _voiceRecordingStopwatch = null;
    });

    if (path == null || discard) {
      if (path != null) {
        unawaited(_deleteFileIfExists(path));
      }
      return;
    }

    final file = File(path);
    final exists = await file.exists();
    final size = exists ? await file.length() : 0;
    final duration = stopwatch?.elapsed ?? Duration.zero;
    if (!mounted) {
      unawaited(_deleteFileIfExists(path));
      return;
    }
    if (!exists || size == 0 || duration < const Duration(milliseconds: 300)) {
      unawaited(_deleteFileIfExists(path));
      showErrorSnackBar(
        context,
        context.l10n.chatRoomRecordingTooShort,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    final pending = _PendingVoiceRecording(
      path: path,
      fileName: path.split(Platform.pathSeparator).last,
      mimeType: _voiceRecordingMimeType(path),
      duration: duration,
    );
    setState(() {
      _pendingVoiceRecording = pending;
      _canSend = true;
    });
  }

  void _clearPendingVoiceRecording() {
    final pending = _pendingVoiceRecording;
    if (pending == null) {
      return;
    }

    _deleteUnqueuedVoiceRecording(pending);
    setState(() {
      _pendingVoiceRecording = null;
      _canSend = _textController.text.trim().isNotEmpty;
    });
    _inputFocusNode.requestFocus();
  }

  void _deleteUnqueuedVoiceRecording(_PendingVoiceRecording recording) {
    if (!identical(recording, _queueingVoiceRecording)) {
      unawaited(_deleteFileIfExists(recording.path));
    }
  }

  Future<void> _sendPendingVoiceRecording() async {
    final pending = _pendingVoiceRecording;
    if (pending == null || identical(_queueingVoiceRecording, pending)) {
      return;
    }

    final replyToEventId = _replyingToMessage?.eventId;
    final failureMessage = context.l10n.chatRoomSendRecordingFailed;
    _returnToLive();
    _queueingVoiceRecording = pending;
    try {
      await Hub.sendAudio(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: pending.fileName,
        mimeType: pending.mimeType,
        sourcePath: pending.path,
        durationMillis: pending.duration.inMilliseconds,
        replyToEventId: replyToEventId,
      );
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, failureMessage, error);
      }
      return;
    } finally {
      _queueingVoiceRecording = null;
    }
    unawaited(_deleteFileIfExists(pending.path));
    if (!mounted || !identical(_pendingVoiceRecording, pending)) {
      return;
    }
    setState(() {
      _pendingVoiceRecording = null;
      _canSend = _textController.text.trim().isNotEmpty;
    });
    _endReplyAfterSending(replyToEventId);
    _inputFocusNode.requestFocus();
  }

  void _sendMessage() {
    final rawText = _textController.text.trim();
    if (rawText.isEmpty) {
      return;
    }

    _returnToLive();
    final processed = _composeMessage();
    final replyToEventId = _replyingToMessage?.eventId;
    unawaited(
      _sendComposerContent(
        () => Hub.sendMessage(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          body: processed.body,
          formattedBody: processed.formattedBody,
          mentions: processed.mentionUserIds,
          replyToEventId: replyToEventId,
        ),
        context.l10n.chatRoomSendMessageFailed,
      ),
    );
    _inputFocusNode.requestFocus();
  }

  void _submitMessageEdit() {
    final message = _editingMessage;
    final eventId = message?.eventId;
    final rawText = _textController.text.trim();
    if (message == null ||
        eventId == null ||
        (rawText.isEmpty && !message.hasAttachment)) {
      return;
    }

    if (_textController.formattedText.trimmed() != _editingOriginalText) {
      final processed = _composeMessage();
      unawaited(
        _sendComposerContent(
          () => Hub.editMessage(
            roomId: widget.roomId,
            threadRootEventId: widget.threadRootEventId,
            focusedEventId: _focusedTimeline?.focusedEventId,
            eventId: eventId,
            body: processed.body,
            formattedBody: processed.formattedBody,
            mentions: processed.mentionUserIds,
          ),
          context.l10n.chatRoomEditMessageFailed,
        ),
      );
    } else {
      _drafts.controller.closeEdit();
    }
    _inputFocusNode.requestFocus();
  }

  void _replyToMessage(ChatMessage message) {
    if (message.eventId == null) {
      return;
    }

    _drafts.controller.closeEdit();
    setState(() {
      _canSend = _textController.text.trim().isNotEmpty;
      _replyingToMessage = message;
      _unresolvedDraftTargetEventId = null;
    });
    _reportComposerChange();
    _inputFocusNode.requestFocus();
  }

  void _handleSelectionChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _startSelection(ChatMessage message) {
    _inputFocusNode.unfocus();
    _selection.start(message);
  }

  /// A global handler rather than a shortcut on a focus node: closing the
  /// context menu that started selection mode restores focus elsewhere, and
  /// Escape must work no matter what is focused.
  bool _handleSelectionEscape(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape ||
        !_selection.isActive ||
        !mounted ||
        ModalRoute.of(context)?.isCurrent == false) {
      return false;
    }
    _selection.clear();
    return true;
  }

  Future<void> _copySelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    await Clipboard.setData(
      ClipboardData(text: selectionClipboardText(messages)),
    );
    _selection.clear();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(context.l10n.chatRoomMessagesCopied(messages.length)),
        ),
      );
    }
  }

  Future<void> _forwardSelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    if (messages.isEmpty || !_selection.canForwardAll) {
      return;
    }
    final summary = await showForwardMessagePage(
      context,
      sourceRoomId: widget.roomId,
      sourceThreadRootEventId: widget.threadRootEventId,
      sourceFocusedEventId: _focusedTimeline?.focusedEventId,
      messages: messages,
    );
    if (!mounted || summary == null) {
      return;
    }
    _selection.clear();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(summary)));
  }

  Future<void> _deleteSelectedMessages() async {
    final messages = _selection.selectedIn(_messages);
    if (messages.isEmpty || !_selection.canDeleteAll) {
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => _DeleteMessageDialog(count: messages.length),
    );
    if (confirmed != true || !mounted) {
      return;
    }
    _selection.clear();
    final roomId = widget.roomId;
    final threadRootEventId = widget.threadRootEventId;
    final focusedEventId = _focusedTimeline?.focusedEventId;
    final failures = await countFailures(
      messages.map((message) => message.eventId!),
      (eventId) => Hub.deleteMessage(
        roomId,
        eventId,
        threadRootEventId: threadRootEventId,
        focusedEventId: focusedEventId,
      ),
    );
    if (!mounted) {
      return;
    }
    final total = messages.length;
    if (failures > 0) {
      showErrorSnackBar(
        context,
        context.l10n.chatRoomMessagesDeleteFailed(total, failures),
        kind: ErrorVisibility.essential,
      );
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.chatRoomMessagesDeleted(total))),
    );
  }

  void _editMessage(ChatMessage message) {
    final eventId = message.eventId;
    if (eventId == null || !message.canEdit) {
      return;
    }

    _discardPendingVoiceRecording();
    _editTargetMessage = message;
    _drafts.controller.startEdit(_editDraftOf(message, eventId));
    _inputFocusNode.requestFocus();
  }

  ComposerDraft _editDraftOf(ChatMessage message, String eventId) =>
      ComposerDraft(
        plainText: message.body,
        htmlText: message.formattedBody,
        target: ComposerDraftTarget.edit(eventId),
      );

  void _discardPendingVoiceRecording() {
    final pendingVoiceRecording = _pendingVoiceRecording;
    if (pendingVoiceRecording != null) {
      _deleteUnqueuedVoiceRecording(pendingVoiceRecording);
    }
    _pendingVoiceRecording = null;
  }

  void _cancelReply() {
    _clearReplyTarget();
    _inputFocusNode.requestFocus();
  }

  void _clearReplyTarget() {
    setState(() {
      _replyingToMessage = null;
      _unresolvedDraftTargetEventId = null;
    });
    _reportComposerChange();
  }

  /// Media are sent as replies of their own, so the composer stops replying
  /// to [replyToEventId] once one went out; a reply picked meanwhile, e.g.
  /// in another room, is kept.
  void _endReplyAfterSending(String? replyToEventId) {
    if (!mounted ||
        replyToEventId == null ||
        _replyingToMessage?.eventId != replyToEventId) {
      return;
    }
    _clearReplyTarget();
  }

  void _cancelEdit() {
    _drafts.controller.closeEdit();
    _inputFocusNode.requestFocus();
  }

  /// Edits and restored drafts come back as HTML, so emoticons already in it
  /// must be known again or they would degrade to plain shortcodes.
  void _rememberEmoticonsIn(String? formattedBody) {
    if (formattedBody == null) {
      return;
    }
    final shortcodePattern = RegExp(r'^:([^:\s]+):$');
    for (final image
        in _MessageMarkupCache.instance.obtain(formattedBody).inlineImages) {
      final shortcode = shortcodePattern.firstMatch(image.alt)?.group(1);
      if (image.isEmoticon && shortcode != null) {
        _emoticonsByShortcode[shortcode] = ImagePackImage(
          shortcode: shortcode,
          url: image.url,
          isSticker: false,
        );
      }
    }
  }

  Future<void> _openImagePackPicker() async {
    final selection = await showModalBottomSheet<_ImagePackSelection>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      builder: (context) => _ImagePackPickerSheet(
        roomId: widget.roomId,
        imagePicker: _imagePicker,
        canSendStickers: _editingMessage == null,
      ),
    );
    if (!mounted || selection == null) {
      return;
    }
    switch (selection.tab) {
      case _ImagePackPickerTab.stickers:
        _sendSticker(selection.image);
      case _ImagePackPickerTab.emoticons:
        _insertEmoticon(selection.image);
    }
  }

  void _sendSticker(ImagePackImage sticker) {
    final replyToEventId = _replyingToMessage?.eventId;
    _returnToLive();
    unawaited(
      _runRoomCommand(
        () => Hub.sendSticker(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          image: sticker,
          replyToEventId: replyToEventId,
        ),
        context.l10n.chatRoomSendStickerFailed,
      ),
    );
    _endReplyAfterSending(replyToEventId);
  }

  void _insertEmoticon(ImagePackImage emoticon) {
    _emoticonsByShortcode[emoticon.shortcode] = emoticon;
    final text = _textController.text;
    final selection = _textController.selection;
    final start = selection.isValid ? selection.start : text.length;
    final end = selection.isValid ? selection.end : text.length;
    final insertion = ':${emoticon.shortcode}:';
    _textController.value = TextEditingValue(
      text: text.replaceRange(start, end, insertion),
      selection: TextSelection.collapsed(offset: start + insertion.length),
    );
    _inputFocusNode.requestFocus();
  }

  bool get _canAddAttachments =>
      _editingMessage == null &&
      !_isPreparingAttachments &&
      !_isPreviewingAttachments;

  Future<void> _pickAndSendImages() => _addAttachments(() async {
    final images = await _imagePicker.pickMultiImage();
    return [
      for (final image in images)
        await inspectAttachmentPath(image.path, mimeType: image.mimeType),
    ];
  });

  Future<void> _pickAndSendFile() => _addAttachments(() async {
    final files = await file_selector.openFiles();
    return [
      for (final file in files)
        await inspectAttachmentPath(file.path, mimeType: file.mimeType),
    ];
  });

  void _dropAttachments(TransferredFiles files) {
    if (!_canAddAttachments) {
      return;
    }
    unawaited(_addAttachments(() => inspectTransferredFiles(files)));
  }

  /// Takes a paste in the composer when the clipboard holds an image or
  /// copied files; with only text there, the composer pastes as usual.
  Future<bool> _pasteAttachments() async {
    if (!_canAddAttachments) {
      return false;
    }
    final clipboard = await AttachmentTransfer.instance.readClipboard();
    if (!mounted) {
      return true;
    }
    switch (clipboard) {
      case ClipboardText():
        return false;
      case ClipboardImageFailure(:final error):
        setState(() {
          _attachmentFailure = _AttachmentFailure(
            _clipboardImageErrorText(context.l10n, error),
            retry: () {
              _dismissAttachmentFailure();
              unawaited(_pasteAttachments());
            },
          );
        });
      case ClipboardImage(:final bytes, :final mimeType):
        unawaited(
          _addAttachments(
            () async => [
              PendingAttachment(
                name: _pastedImageFileName(mimeType),
                mimeType: mimeType,
                data: AttachmentBytes(bytes),
              ),
            ],
          ),
        );
      case ClipboardFiles(:final files):
        unawaited(_addAttachments(() => inspectTransferredFiles(files)));
    }
    return true;
  }

  void _dismissAttachmentFailure() {
    setState(() {
      _attachmentFailure = null;
    });
  }

  String _pastedImageFileName(String mimeType) {
    final extension = switch (mimeType) {
      'image/jpeg' => 'jpg',
      final type => type.split('/').last,
    };
    final timestamp = DateFormat('yyyyMMdd-HHmmss').format(DateTime.now());
    return 'pasted-$timestamp.$extension';
  }

  /// Collects attachments from one source and previews them. Cancelling a
  /// picker or the preview leaves the composer as it was.
  Future<void> _addAttachments(
    Future<List<PendingAttachment>> Function() collect,
  ) async {
    if (!_canAddAttachments) {
      return;
    }
    setState(() {
      _isPreparingAttachments = true;
      _attachmentFailure = null;
    });
    List<PendingAttachment> attachments;
    try {
      attachments = await collect();
    } catch (_) {
      if (mounted) {
        setState(() {
          _attachmentFailure = _AttachmentFailure(
            context.l10n.attachmentAddFailed,
            retry: () => unawaited(_addAttachments(collect)),
          );
        });
      }
      return;
    } finally {
      if (mounted) {
        setState(() {
          _isPreparingAttachments = false;
        });
      }
    }
    if (!mounted || attachments.isEmpty || _editingMessage != null) {
      return;
    }
    await _previewAttachments(attachments);
  }

  Future<void> _previewAttachments(List<PendingAttachment> attachments) async {
    final replyingTo = _replyingToMessage;
    final replyToEventId = replyingTo?.eventId;
    var sentAny = false;
    setState(() {
      _isPreviewingAttachments = true;
    });
    try {
      await _showAttachmentSheet(
        context,
        _AttachmentSendSheet(
          attachments: attachments,
          replyingToName: replyingTo?.senderName,
          onSend:
              (
                attachment, {
                required caption,
                required isSpoiler,
                required cancellation,
              }) async {
                await _sendAttachment(
                  attachment,
                  caption: caption,
                  isSpoiler: isSpoiler,
                  replyToEventId: replyToEventId,
                  cancellation: cancellation,
                );
                sentAny = true;
              },
          onEditImage: _editAttachmentImage,
        ),
      );
    } finally {
      if (mounted) {
        setState(() {
          _isPreviewingAttachments = false;
        });
      }
    }
    if (!mounted || !sentAny) {
      return;
    }
    _returnToLive();
    _endReplyAfterSending(replyToEventId);
  }

  /// Returns once the attachment waits in the room's send queue; upload
  /// failures after that show on its local echo, where it can be retried.
  Future<void> _sendAttachment(
    PendingAttachment attachment, {
    required String? caption,
    required bool isSpoiler,
    required String? replyToEventId,
    required Cancellation cancellation,
  }) async {
    final data = attachment.data;
    if (attachment.isImage) {
      final size = switch ((attachment.width, attachment.height)) {
        (final width?, final height?) => Size(
          width.toDouble(),
          height.toDouble(),
        ),
        _ => switch (data) {
          AttachmentFile(:final path) => await _decodeImageFileSize(path),
          AttachmentBytes(:final bytes) => await _decodeImageSize(bytes),
        },
      };
      await Hub.sendImage(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: attachment.name,
        mimeType: attachment.mimeType,
        sourcePath: data is AttachmentFile ? data.path : null,
        bytes: data is AttachmentBytes ? data.bytes : null,
        width: size?.width.round() ?? 0,
        height: size?.height.round() ?? 0,
        replyToEventId: replyToEventId,
        isSpoiler: isSpoiler,
        caption: caption,
      );
      return;
    }
    switch (data) {
      case AttachmentFile(:final path, :final size)
          when attachment.mimeType.startsWith('video/'):
        await _sendVideo(
          attachment,
          path: path,
          size: size,
          caption: caption,
          replyToEventId: replyToEventId,
          cancellation: cancellation,
        );
      case AttachmentFile(:final path, :final size):
        await Hub.sendFile(
          roomId: widget.roomId,
          threadRootEventId: widget.threadRootEventId,
          fileName: attachment.name,
          mimeType: attachment.mimeType,
          sourcePath: path,
          fileSize: size,
          caption: caption,
          replyToEventId: replyToEventId,
        );
      case AttachmentBytes():
        throw ArgumentError.value(
          attachment.mimeType,
          'attachment',
          'only images are sent from memory',
        );
    }
  }

  /// A video the platform cannot read is still sent, only without a still
  /// frame or size for the timeline to show before it is played; one given
  /// up on while it is read is not sent.
  Future<void> _sendVideo(
    PendingAttachment attachment, {
    required String path,
    required int size,
    required String? caption,
    required String? replyToEventId,
    required Cancellation cancellation,
  }) async {
    final metadata = await VideoMetadataReader.read(
      path,
      cancelled: cancellation.whenCancelled,
    );
    try {
      if (cancellation.isCancelled) {
        return;
      }
      await Hub.sendVideo(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: attachment.name,
        mimeType: attachment.mimeType,
        sourcePath: path,
        fileSize: size,
        width: metadata?.width ?? 0,
        height: metadata?.height ?? 0,
        duration: metadata?.duration,
        thumbnail: metadata?.thumbnail,
        caption: caption,
        replyToEventId: replyToEventId,
      );
    } finally {
      if (metadata?.thumbnail case final thumbnail?) {
        unawaited(
          File(thumbnail.path).delete().then<void>((_) {}, onError: (_) {}),
        );
      }
    }
  }

  Future<PendingAttachment?> _editAttachmentImage(
    PendingAttachment attachment, {
    required bool Function() isStillWanted,
  }) async {
    final Uint8List bytes;
    try {
      bytes = switch (attachment.data) {
        AttachmentFile(:final path) => await File(path).readAsBytes(),
        AttachmentBytes(:final bytes) => bytes,
      };
    } on FileSystemException {
      return null;
    }
    if (!mounted || !isStillWanted()) {
      return null;
    }
    // The preview is a dialog on the root navigator; the editor goes above it.
    final result = await Navigator.of(context, rootNavigator: true)
        .push<_ImageEditorResult>(
          MaterialPageRoute(
            builder: (context) => _ImageEditorPage(
              bytes: bytes,
              entryPoint: _ImageEditorEntryPoint.attachment,
            ),
          ),
        );
    if (result == null || result.action != _ImageEditorAction.apply) {
      return null;
    }
    return PendingAttachment(
      name: _editedImageFileName(attachment.name),
      mimeType: 'image/png',
      data: AttachmentBytes(result.bytes),
      width: result.width,
      height: result.height,
    );
  }

  Future<Size?> _decodeImageSize(Uint8List bytes) async =>
      _readImageSize(await ui.ImmutableBuffer.fromUint8List(bytes));

  /// Reads the file into an engine buffer instead of the Dart heap, so a batch
  /// of photos is never held in Dart memory just to learn their dimensions.
  Future<Size?> _decodeImageFileSize(String path) async {
    final ui.ImmutableBuffer buffer;
    try {
      buffer = await ui.ImmutableBuffer.fromFilePath(path);
    } catch (_) {
      return null;
    }
    return _readImageSize(buffer);
  }

  Future<Size?> _readImageSize(ui.ImmutableBuffer buffer) async {
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        return Size(descriptor.width.toDouble(), descriptor.height.toDouble());
      } finally {
        descriptor.dispose();
      }
    } catch (_) {
      return null;
    } finally {
      buffer.dispose();
    }
  }

  String _editedImageFileName(String fileName) {
    final dotIndex = fileName.lastIndexOf('.');
    final baseName = dotIndex <= 0 ? fileName : fileName.substring(0, dotIndex);
    return '${baseName}_edited.png';
  }

  void _markLatestLoadedMessageAsRead() {
    // Read receipts are only tracked for the main timeline; in-thread
    // replies do not count towards the room's unread state. A focused
    // timeline usually stops well before the latest message.
    if (_isThread || _isFocused || _messages.isEmpty) {
      return;
    }

    final latestMessageId = _messages.last.id;
    if (_lastReadReceiptMessageId == latestMessageId) {
      return;
    }

    _lastReadReceiptMessageId = latestMessageId;
    unawaited(_sendReadReceipt(widget.roomId));
  }

  /// A failed receipt is not retried here: the hub remembers it and resends
  /// it once sync recovers, so the latest message stays marked as attempted.
  Future<void> _sendReadReceipt(String roomId) async {
    try {
      await Hub.markRoomAsRead(roomId);
    } on HubException catch (error) {
      if (mounted && roomId == widget.roomId) {
        showHubErrorSnackBar(
          context,
          context.l10n.chatRoomMarkAsReadFailed,
          error,
          kind: ErrorVisibility.background,
        );
      }
    }
  }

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

  void _openEncryptionSettings() {
    Navigator.of(context)
        .push(MaterialPageRoute(builder: (_) => const EncryptionPage()));
  }

  void _openRoomDetails() {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) =>
            RoomDetailsPage(roomId: widget.roomId, roomName: _roomName),
      ),
    );
  }

  void _openThread(
    String rootEventId, {
    bool focusComposer = false,
    String? jumpToEventId,
  }) {
    final roomWidth = context.size?.width ?? 0;
    if (roomWidth >= _threadSidePaneMinRoomWidth) {
      setState(() {
        // A new pane for a jump, so an open pane of the same thread shows
        // the target too.
        if (_sidePaneThreadRootEventId != rootEventId ||
            jumpToEventId != null) {
          _sidePaneThreadRootEventId = rootEventId;
          _sidePaneThreadKey = GlobalKey();
        }
        _sidePaneThreadJumpEventId = jumpToEventId;
        _focusSidePaneThreadComposer = focusComposer;
      });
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
            timelineFactory: widget.timelineFactory,
            focusComposerOnOpen: focusComposer,
            onBack: () => Navigator.of(routeContext).pop(),
          ),
        ),
      ),
    );
  }

  void _closeSidePaneThread() {
    if (_sidePaneThreadRootEventId == null) {
      return;
    }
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

  void _openUserProfile(ChatMessage message) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: message.senderId,
          displayName: message.senderName,
          avatarUrl: message.senderAvatarUrl,
          sourceRoomId: widget.roomId,
        ),
      ),
    );
  }

  void _openUserProfileByUserId(String userId) {
    final member = _roomMembers.where((m) => m.userId == userId).firstOrNull;
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: userId,
          displayName: member?.displayName ?? userId,
          avatarUrl: member?.avatarUrl,
          sourceRoomId: widget.roomId,
        ),
      ),
    );
  }

  void _openImageGallery(ChatMessage message) {
    final images = _messages
        .where(
          (message) =>
              message.hasImage &&
              !message.isSticker &&
              !_isMediaSpoilerHidden(
                messageId: message.id,
                isSpoiler: message.isSpoiler,
              ),
        )
        .map(_GalleryImageItem.fromMessage)
        .toList(growable: false);
    if (images.isEmpty) {
      return;
    }

    final initialIndex = images.indexWhere(
      (image) => image.messageId == message.id,
    );
    unawaited(
      Navigator.of(context)
          .push(
            MaterialPageRoute(
              builder: (context) => _ImageGalleryPage(
                roomId: widget.roomId,
                images: images,
                initialIndex: initialIndex < 0 ? 0 : initialIndex,
                onSaveEditedImage: (bytes) =>
                    _saveEditedGalleryImage(context, bytes),
              ),
            ),
          )
          .then((_) {
            if (mounted) {
              _handleTwoPaneTransition();
            }
          }),
    );
  }

  void _jumpToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }
    _scrollController.jumpTo(_scrollController.position.minScrollExtent);
    if (_showJumpToBottomButton && !_isFocused) {
      setState(() {
        _showJumpToBottomButton = false;
      });
    }
  }

  void _animateToBottom() {
    if (!_scrollController.hasClients) {
      return;
    }

    unawaited(
      _scrollController.animateTo(
        _scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOutCubic,
      ),
    );
  }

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
      return roomContent;
    }

    final threadPane = ChatRoomPage(
      key: _sidePaneThreadKey,
      roomId: widget.roomId,
      roomName: _roomName,
      threadRootEventId: threadRootEventId,
      initialJumpEventId: _sidePaneThreadJumpEventId,
      timelineFactory: widget.timelineFactory,
      focusComposerOnOpen: _focusSidePaneThreadComposer,
      backIcon: Icons.close,
      onBack: _closeSidePaneThread,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        // Shrinking the window below the side-pane width lets the thread take
        // over the whole room area until it is closed.
        if (constraints.maxWidth < _threadSidePaneMinRoomWidth) {
          return Stack(
            children: [
              Offstage(child: roomContent),
              threadPane,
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
            SizedBox(width: threadPaneWidth, child: threadPane),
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
                        roomName: _roomName,
                        directUserId: widget.directUserId,
                        chatFontScale: chatFontScale,
                        onBack: widget.onBack,
                        onSearch: () => unawaited(_openMessageSearch()),
                        onOpenRoomDetails: _openRoomDetails,
                        onOpenThreads: () => unawaited(_openThreadsList()),
                        onLeaveRoom: widget.onLeaveRoom,
                        isLeaveRoomPending: widget.isLeaveRoomPending,
                      ),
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
              Expanded(
                child: _hasTimelineOpenFailed && _messages.isEmpty
                    ? _TimelineUnavailable(onRetry: _reopenTimeline)
                    : _isLoading
                    ? const Center(child: CircularProgressIndicator())
                    : Stack(
                        children: [
                          _MessageList(
                            key: _messageListKey,
                            roomId: widget.roomId,
                            threadRootEventId: widget.threadRootEventId,
                            focusedEventId: _focusedTimeline?.focusedEventId,
                            messages: _messages,
                            replyTargets: _timelineMessages,
                            extentRevision: _messageExtentRevision,
                            messageRevision: _messageDataRevision,
                            interactionRevision: _messageInteractionRevision,
                            readReceiptsByMessageId: _readReceiptsByMessageId(),
                            typingUsers: _typingUsers,
                            scrollController: _scrollController,
                            isLoadingPreviousMessages:
                                _isLoadingPreviousMessages,
                            hasMorePreviousMessages: _hasMorePreviousMessages,
                            hasPreviousMessagesLoadFailed:
                                _hasPreviousMessagesLoadFailed,
                            onRetryPreviousMessages: _retryPreviousMessages,
                            chatFontScale: chatFontScale,
                            onOpenUserProfile: _openUserProfile,
                            onOpenUserProfileByUserId: _openUserProfileByUserId,
                            onMention: _onMentionMessage,
                            onOpenImage: _openImageGallery,
                            onReplyToMessage: _replyToMessage,
                            onEditMessage: _editMessage,
                            selection: _selection,
                            onSelectMessage: _startSelection,
                            onOpenReplyTarget: _jumpToEvent,
                            onMissingReplyReferences:
                                _requestMissingReplyMessages,
                            isReactionTogglePending: _isReactionTogglePending,
                            onToggleReaction: _toggleMessageReaction,
                            onVotePoll: _votePoll,
                            onEndPoll: _confirmEndPoll,
                            onOpenThread: _isThread ? null : _openThread,
                            onReplyInThread: _isThread
                                ? null
                                : (rootEventId) => _openThread(
                                    rootEventId,
                                    focusComposer: true,
                                  ),
                          ),
                          PositionedDirectional(
                            end: 16,
                            bottom: 16,
                            child: AnimatedScale(
                              scale: _showJumpToBottomButton ? 1 : 0.85,
                              duration: const Duration(milliseconds: 160),
                              curve: Curves.easeOutCubic,
                              child: AnimatedOpacity(
                                opacity: _showJumpToBottomButton ? 1 : 0,
                                duration: const Duration(milliseconds: 160),
                                curve: Curves.easeOutCubic,
                                child: IgnorePointer(
                                  ignoring: !_showJumpToBottomButton,
                                  child: FloatingActionButton.small(
                                    heroTag:
                                        'jump-to-bottom-${widget.roomId}-${widget.threadRootEventId}',
                                    tooltip: _isFocused
                                        ? context.l10n.chatRoomJumpToLatest
                                        : context.l10n.chatRoomScrollToBottom,
                                    onPressed: _isFocused
                                        ? _returnToLive
                                        : _animateToBottom,
                                    child: const Icon(Icons.arrow_downward),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
              ),
              // Kept mounted while hidden so a half-written draft, reply or
              // voice recording survives a round trip through selection mode.
              Visibility(
                visible: !isSelecting,
                maintainState: true,
                child: _ComposeBar(
                  textController: _textController,
                  focusNode: _inputFocusNode,
                  canSend: _canSend,
                  isPickingImages: _isPreparingAttachments,
                  attachmentFailure: _attachmentFailure,
                  onDismissAttachmentFailure: _dismissAttachmentFailure,
                  isRecordingVoice: _isRecordingVoice,
                  pendingVoiceRecording: _pendingVoiceRecording,
                  replyingToMessage: _replyingToMessage,
                  editingMessage: _editingMessage,
                  hintText: _isThread
                      ? context.l10n.composeThreadReplyHint
                      : context.l10n.composeMessageHint,
                  chatFontScale: chatFontScale,
                  onSend: _submitComposeAction,
                  onPickImages: _pickAndSendImages,
                  onPickFile: _pickAndSendFile,
                  onPasteAttachments: AttachmentTransfer.instance.isSupported
                      ? _pasteAttachments
                      : null,
                  onStartVoiceRecording: _startVoiceRecording,
                  onFinishVoiceRecording: _finishVoiceRecording,
                  onClearPendingVoiceRecording: _clearPendingVoiceRecording,
                  onCreatePoll: _showCreatePollDialog,
                  onOpenImagePacks: _openImagePackPicker,
                  onCancelReply: _cancelReply,
                  onCancelEdit: _cancelEdit,
                  onResumePendingEdit: _isShowingPendingEdit
                      ? _resumePendingEdit
                      : null,
                  mentionSuggestions: _filteredMentionSuggestions,
                  onSelectMention: _selectMention,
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

/// How a freshly pulled message snapshot differs from the displayed list.
enum _MessageListChange { unchanged, append, olderInserted, other }
