import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_background_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/bubble/link_preview_card.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_header.dart';
import 'package:meteor/pages/chat_room/chat_room_region.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/pages/chat_room/composer/composer_attachments.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/pages/chat_room/identity_warning_banner.dart';
import 'package:meteor/pages/chat_room/key_download_banner.dart';
import 'package:meteor/pages/chat_room/message_actions/chat_message_actions.dart';
import 'package:meteor/pages/chat_room/message_keys.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/pinned/pinned_messages_page.dart';
import 'package:meteor/pages/chat_room/room_left_banner.dart';
import 'package:meteor/pages/chat_room/room_members.dart';
import 'package:meteor/pages/chat_room/room_replaced_banner.dart';
import 'package:meteor/pages/chat_room/room_status.dart';
import 'package:meteor/pages/chat_room/thread_pane_slide.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/pages/chat_room/timeline/jump_buttons.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/pages/knock_requests/knock_requests_banner.dart';
import 'package:meteor/pages/room_details_page.dart';
import 'package:meteor/pages/thread_list_page.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/link_previews.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/shortcuts/shortcuts_help_dialog.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/attachment_drop_region.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/back_scope.dart';

/// Forgets the media, previews and per-room state the chat room keeps across
/// visits, so none of it outlives the account it was loaded for.
void clearChatRoomCaches() {
  MessageAudioPlaybackController.instance.forgetSession();
  MessageAudioRepository.instance.clear();
  MessageAudioTranscriptionRepository.instance.clear();
  SpoilerReveals.instance.clear();
  ExpandedDetails.instance.clear();
  MessageDocumentCache.instance.clear();
  LinkPreviews.instance.clear();
  ImagePackStore.instance.clear();
  ThreadLatestReply.clearCache();
  clearTimelineCaches();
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

  /// Whose profile the header leads to: unlike [directUserId], nobody once
  /// the chat is not with one person.
  final DirectPartner? directPartner;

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

  /// Where files shared from other apps come from once they were sent to this
  /// room; [IncomingShares.instance] unless a test passes its own.
  final IncomingShares? shares;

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
    this.directPartner,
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
    this.shares,
  });

  @override
  State<ChatRoomPage> createState() => _ChatRoomPageState();
}

/// Leaves the room, asking first unless the user already [confirmed] it
/// elsewhere, e.g. in the report dialog.
typedef LeaveRoomCallback = void Function({bool confirmed});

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
    implements
        ChatRoomShortcutTarget,
        ChatRoomLinkTarget,
        VoiceRecorderHost,
        ComposerAttachmentsHost,
        ChatComposerHost,
        ChatMessageActionsHost,
        ChatTimelineHost {
  static const double _threadSidePaneMinRoomWidth = 820;

  late final ChatRoomStatus _status;
  late final ChatRoomMembers _members;

  String get _roomName => _status.roomName;

  /// Leaving is only offered while the user is in the room.
  LeaveRoomCallback? get _onLeaveRoom =>
      _status.allowsTakingPart ? widget.onLeaveRoom : null;

  bool _hasHandledTwoPaneTransition = false;

  String? _sidePaneThreadRootEventId;
  GlobalKey? _sidePaneThreadKey;

  /// The key of a pane that is yet to be shown, which slides in when it is.
  GlobalKey? _openingSidePaneThreadKey;
  String? _sidePaneThreadJumpEventId;
  bool _focusSidePaneThreadComposer = false;

  /// A closed pane still sliding out over the room.
  _ClosingThreadPane? _closingSidePaneThread;
  final GlobalKey _roomContentKey = GlobalKey();

  bool get _isThread => widget.threadRootEventId != null;

  /// Captured once, as tests replace the controller between pages.
  final MessageAudioPlaybackController _voicePlayback =
      MessageAudioPlaybackController.instance;
  late final VoiceQueueSource _voiceQueue = VoiceQueueSource(
    roomId: widget.roomId,
    threadRootEventId: widget.threadRootEventId,
    readRoomName: () => _roomName,
    readMessages: () => _timeline.timelineMessages,
    readTimeline: () => _timeline.source,
  );

  /// Bumped after every snapshot that changed the messages, for what follows
  /// one message outside the list, like the open list of who reacted.
  final ValueNotifier<int> _timelineChanges = ValueNotifier(0);

  late final VoiceRecorder _voiceRecorder;
  late final ChatComposer _composer;
  late final ChatTimeline _timeline;
  late final MessageKeys _messageKeys;

  @override
  VoiceRecorder get voiceRecorder => _voiceRecorder;

  @override
  List<ChatMessage> get timelineMessages => _timeline.timelineMessages;

  @override
  List<RoomMember> get roomMembers => _members.members;

  @override
  bool get roomMembersLoaded => _members.isLoaded;

  @override
  bool get canNotifyRoom => _members.canNotifyRoom;

  @override
  Future<void> requestRoomMembers() => _members.request();

  @override
  bool editLastOwnMessage() => _messageKeys.editLastOwnMessage();

  late final ChatMessageActions _messageActions;

  @override
  ChatComposer get composer => _composer;

  @override
  List<ChatMessage> get messages => _timeline.messages;

  @override
  ValueNotifier<int> get timelineChanges => _timelineChanges;

  @override
  void handleTwoPaneTransition() => _handleTwoPaneTransition();

  @override
  String get roomName => _roomName;

  @override
  bool get isThread => _isThread;

  @override
  String? get directUserId => widget.directUserId;

  @override
  DirectPartner? get directPartner => widget.directPartner;

  @override
  void openThread(
    String rootEventId, {
    bool focusComposer = false,
    String? jumpToEventId,
  }) => _openThread(
    rootEventId,
    focusComposer: focusComposer,
    jumpToEventId: jumpToEventId,
  );

  @override
  void jumpToEvent(String eventId) => _timeline.jumpToEvent(eventId);

  @override
  Future<bool> fetchReplyDetails(String replyEventId) =>
      _timeline.fetchReplyDetails(replyEventId);

  @override
  void finishDissolving(String messageId) =>
      _timeline.finishDissolving(messageId);

  @override
  FormattingTextEditingController get textController =>
      _composer.textController;

  @override
  FocusNode get inputFocusNode => _composer.inputFocusNode;

  @override
  ChatMessage? get replyingToMessage => _composer.replyingToMessage;

  @override
  ChatMessage? get editingMessage => _composer.editingMessage;

  @override
  void returnToLive() => _timeline.returnToLive();

  @override
  void endReplyAfterSending(String? replyToEventId) =>
      _composer.endReplyAfterSending(replyToEventId);

  late final ComposerAttachments _attachments;

  @override
  bool get isClosedToSending => _status.isClosedToSending;

  @override
  IncomingShares get shares => widget.shares ?? IncomingShares.instance;

  @override
  void setEditAside() => _composer.setEditAside();

  @override
  void takeSharedFilesAfterFrame() => _attachments.takeSharedFilesAfterFrame();

  @override
  MediaPicker get mediaPicker => widget.mediaPicker;

  @override
  VideoMetadataRead get readVideoMetadata => widget.readVideoMetadata;

  @override
  ChatTimelineFactory get timelineFactory => widget.timelineFactory;

  @override
  MessageSelectionController get selection => _messageActions.selection;

  @override
  OwnDeletions get ownDeletions => _messageActions.ownDeletions;

  @override
  void resolveDraftTargetFromTimeline() =>
      _composer.resolveDraftTargetFromTimeline();

  @override
  void continueReplyMoveWith(List<ChatMessage> messages) =>
      _messageKeys.continueReplyMoveWith(messages);

  @override
  void continueReplyMoveWithPagination() =>
      _messageKeys.continueReplyMoveWithPagination();

  /// Every part of the page. Each region looks at what it shows whenever
  /// one of them changed, as they change each other.
  late final Listenable _parts = Listenable.merge([
    _voiceRecorder,
    _attachments,
    _composer,
    _timeline,
    _messageActions,
    _status,
    _members,
  ]);

  /// What the messages are built from besides the room's status.
  late final Listenable _messageParts = Listenable.merge([
    _timeline,
    _members,
    _messageActions,
  ]);

  /// What the compose bar is built from.
  late final Listenable _composeParts = Listenable.merge([
    _composer,
    _attachments,
    _voiceRecorder,
  ]);

  bool get _isSelecting => _messageActions.selection.isActive;

  /// What of the parts the page itself hands on, to the thread beside the
  /// room; all else is shown by a [ChatRoomRegion] of its own.
  Object? get _handedOn =>
      _sidePaneThreadRootEventId == null && _closingSidePaneThread == null
      ? null
      : (_roomName, _status.successor);
  Object? _lastHandedOn;

  void _onPartChanged() {
    final handedOn = _handedOn;
    if (handedOn != _lastHandedOn) {
      setState(() => _lastHandedOn = handedOn);
    }
  }

  Widget _region({
    Object? Function()? shows,
    Listenable? follows,
    Widget? child,
    required TransitionBuilder builder,
  }) => ChatRoomRegion(
    parts: _parts,
    shows: shows,
    follows: follows,
    builder: builder,
    child: child,
  );

  @override
  void initState() {
    super.initState();
    _chatSounds = ChatSoundsScope.maybeOf(context);
    _voiceRecorder = VoiceRecorder(
      this,
      context: context,
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    )..addListener(_onVoiceRecorderChanged);
    _attachments = ComposerAttachments(
      this,
      context: context,
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _voicePlayback.attachQueue(_voiceQueue);
    _composer = ChatComposer(
      this,
      context: context,
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _timeline = ChatTimeline(
      this,
      context: context,
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _messageKeys = MessageKeys(
      context: context,
      composer: _composer,
      voiceRecorder: _voiceRecorder,
      timeline: _timeline,
      canFocusComposer: () => _canFocusComposer,
    );
    _messageActions = ChatMessageActions(
      this,
      context: context,
      roomId: widget.roomId,
      threadRootEventId: widget.threadRootEventId,
    );
    _status = ChatRoomStatus(
      roomId: widget.roomId,
      isThread: _isThread,
      opened: _openedRoom,
      onUnreadMentionsCount: _timeline.onSyncedUnreadMentionCount,
    );
    _members = ChatRoomMembers(
      roomId: widget.roomId,
      isMentionListOpen: () => _composer.mentions.query != null,
      onLoaded: _composer.refreshMentionSuggestions,
    );
    _parts.addListener(_onPartChanged);
    _requestDirectPartnerProfile();
    _timeline.start(
      initialJumpEventId: widget.initialJumpEventId,
      unreadMentionsCount: widget.unreadMentionsCount,
    );
    if (widget.focusComposerOnOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          _composer.inputFocusNode.requestFocus();
        }
      });
    }
    _attachments.watchSharedFiles();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _timeline.didChangeDependencies();
    _composer.didChangeDependencies();
  }

  OpenedRoom get _openedRoom => (
    name: widget.roomName,
    joinedMembersCount: widget.joinedMembersCount,
    successor: widget.successor,
    predecessor: widget.predecessor,
  );

  @override
  void didUpdateWidget(covariant ChatRoomPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    _status.updateOpened(_openedRoom);
    if (oldWidget.directPartner?.userId != widget.directPartner?.userId) {
      _requestDirectPartnerProfile();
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
    _parts.removeListener(_onPartChanged);
    _members.dispose();
    _timelineChanges.dispose();
    final isTimelineKeptOpen = _voicePlayback.detachQueue(_voiceQueue);
    _composer.dispose();
    _timeline.dispose(keepShownOpen: isTimelineKeptOpen);
    _messageActions.dispose();
    _status.dispose();
    _voiceRecorder.dispose();
    _chatSounds?.setRecording(this, recording: false);
    _attachments.dispose();
    super.dispose();
  }

  @override
  void cueChatSound(ChatSoundCue cue) {
    _chatSounds?.cue(cue, roomMode: _status.notificationMode);
  }

  /// Taken in [initState], as [dispose] still tells it of the recorder.
  late final ChatSounds? _chatSounds;

  void _onVoiceRecorderChanged() {
    _chatSounds?.setRecording(this, recording: _voiceRecorder.isRecording);
  }

  @override
  void onMessagesApplied() {
    _members.requestForReadReceipts(_timeline.messages);
    _timelineChanges.value++;
    _voicePlayback.handleQueueChanged(_voiceQueue);
  }

  @override
  void focusComposer() {
    if (_canFocusComposer) {
      _composer.inputFocusNode.requestFocus();
    }
  }

  bool get _canFocusComposer =>
      !_messageActions.selection.isActive &&
      !_status.isClosedToSending &&
      _composer.inputFocusNode.context != null;

  @override
  void searchMessages() => unawaited(_timeline.openMessageSearch());

  @override
  void replyToAdjacentMessage({required bool older}) =>
      _messageKeys.moveReplyTarget(older: older);

  @override
  void showEvent(String eventId) => _timeline.jumpToEvent(eventId);

  late final Map<Type, Action<Intent>> _shortcutActions = {
    SearchRoomMessagesIntent: AppShortcutAction<SearchRoomMessagesIntent>(
      onInvoke: searchMessages,
    ),
    FocusComposerIntent: AppShortcutAction<FocusComposerIntent>(
      onInvoke: focusComposer,
      enabledWhen: () =>
          _canFocusComposer && !_composer.inputFocusNode.hasPrimaryFocus,
    ),
    ShowShortcutsHelpIntent: AppShortcutAction<ShowShortcutsHelpIntent>(
      onInvoke: () => unawaited(showShortcutsHelpDialog(context)),
    ),
    ReplyToAdjacentMessageIntent:
        AppShortcutAction<ReplyToAdjacentMessageIntent>.withIntent(
          onInvoke: (intent) => replyToAdjacentMessage(older: intent.older),
          enabledWhen: () => _messageKeys.canMoveReplyTarget,
        ),
    JumpToDateIntent: AppShortcutAction<JumpToDateIntent>(
      onInvoke: () => unawaited(_timeline.pickDateToJumpTo()),
      enabledWhen: () => _timeline.canJumpToDate && !_isThread,
    ),
  };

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

  /// Has the other member's name and avatar at hand by the time the user
  /// opens their profile from the header.
  void _requestDirectPartnerProfile() {
    if (widget.directPartner case final partner? when !_isThread) {
      _members.profiles.request([partner.userId]);
    }
  }

  void _openDirectPartnerProfile(DirectPartner partner) {
    final profile = _members.profiles[partner.userId];
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: partner.userId,
          displayName: profile?.displayName ?? partner.userId,
          avatarUrl: profile?.avatarUrl,
          sourceRoomId: widget.roomId,
          fromDirectChat: partner.isPresent,
        ),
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
        _timeline.messageListKey.currentState?.keepEventInPlace(rootEventId);
      }
      // A new pane for a jump, so an open pane of the same thread shows the
      // target too.
      final needsNewPane =
          _sidePaneThreadRootEventId != rootEventId || jumpToEventId != null;
      setState(() {
        if (needsNewPane) {
          _sidePaneThreadRootEventId = rootEventId;
          _sidePaneThreadKey = _openingSidePaneThreadKey = GlobalKey();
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
            directPartner: widget.directPartner,
            successor: _status.successor,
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
    _timeline.messageListKey.currentState?.keepEventInPlace(threadRootEventId);
    setState(() {
      if (_sidePaneThreadKey case final key?) {
        _closingSidePaneThread = (
          key: key,
          rootEventId: threadRootEventId,
          jumpEventId: _sidePaneThreadJumpEventId,
        );
      }
      _sidePaneThreadRootEventId = null;
      _sidePaneThreadKey = _openingSidePaneThreadKey = null;
      _sidePaneThreadJumpEventId = null;
    });
  }

  void _forgetClosedSidePaneThread() {
    setState(() => _closingSidePaneThread = null);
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
    _lastHandedOn = _handedOn;
    _handleTwoPaneTransition();
    final roomContent = KeyedSubtree(
      key: _roomContentKey,
      child: Actions(
        actions: _shortcutActions,
        child: GalleryThumbnailScope(
          thumbnails: _messageActions.galleryThumbnails,
          child: _buildTimelineContent(context),
        ),
      ),
    );
    final threadRootEventId = _sidePaneThreadRootEventId;
    final closingPane = _closingSidePaneThread;
    if (threadRootEventId == null && closingPane == null) {
      _timeline.noteRoomTimelineShown(isShown: true);
      return roomContent;
    }

    Widget buildThreadPane({
      required GlobalKey? key,
      required String rootEventId,
      required String? jumpEventId,
      required bool isBesideRoomTimeline,
    }) => ChatRoomPage(
      key: key,
      roomId: widget.roomId,
      roomName: _roomName,
      threadRootEventId: rootEventId,
      initialJumpEventId: jumpEventId,
      directUserId: widget.directUserId,
      directPartner: widget.directPartner,
      successor: _status.successor,
      timelineFactory: widget.timelineFactory,
      focusComposerOnOpen: _focusSidePaneThreadComposer,
      backIcon: Icons.close,
      onBack: _closeSidePaneThread,
      isBesideRoomTimeline: isBesideRoomTimeline,
    );
    final divider = VerticalDivider(
      width: 1,
      thickness: 1,
      color: Theme.of(context).colorScheme.outlineVariant,
    );
    final isMotionReduced = Motion.of(context).isReduced;
    return LayoutBuilder(
      builder: (context, constraints) {
        // Shrinking the window below the side-pane width lets the thread take
        // over the whole room area until it is closed.
        final isThreadTakingOver =
            constraints.maxWidth < _threadSidePaneMinRoomWidth;
        _timeline.noteRoomTimelineShown(
          isShown: threadRootEventId == null || !isThreadTakingOver,
        );
        final paneWidth =
            (constraints.maxWidth * 0.4).clamp(360.0, 480.0).toDouble() +
            divider.width!;
        if (threadRootEventId == null) {
          // Nothing is left to slide out where the pane covered the room, or
          // when motion is reduced, even with the pane halfway out.
          if (isThreadTakingOver || isMotionReduced) {
            _closingSidePaneThread = null;
            return roomContent;
          }
          final pane = closingPane!;
          // The room has its whole width back at once, and the pane leaves
          // over it.
          return Stack(
            fit: StackFit.expand,
            children: [
              roomContent,
              PositionedDirectional(
                top: 0,
                bottom: 0,
                end: 0,
                width: paneWidth,
                child: ThreadPaneSlide(
                  key: ObjectKey(pane.key),
                  isOpening: false,
                  onClosed: _forgetClosedSidePaneThread,
                  child: Row(
                    children: [
                      divider,
                      Expanded(
                        child: buildThreadPane(
                          key: pane.key,
                          rootEventId: pane.rootEventId,
                          jumpEventId: pane.jumpEventId,
                          isBesideRoomTimeline: true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        }
        final paneKey = _sidePaneThreadKey;
        final isOpening = identical(_openingSidePaneThreadKey, paneKey);
        _openingSidePaneThreadKey = null;
        Widget openPane({required bool isBesideRoomTimeline}) =>
            buildThreadPane(
              key: paneKey,
              rootEventId: threadRootEventId,
              jumpEventId: _sidePaneThreadJumpEventId,
              isBesideRoomTimeline: isBesideRoomTimeline,
            );
        if (isThreadTakingOver) {
          return Stack(
            children: [
              Offstage(child: roomContent),
              openPane(isBesideRoomTimeline: false),
            ],
          );
        }
        return Row(
          children: [
            Expanded(child: roomContent),
            SizedBox(
              width: paneWidth,
              // The ground the pane slides in over, where the room has
              // already made way for it.
              child: ColoredBox(
                color: Theme.of(context).colorScheme.surface,
                child: ThreadPaneSlide(
                  key: ObjectKey(paneKey),
                  isOpening: isOpening,
                  child: Row(
                    children: [
                      divider,
                      Expanded(child: openPane(isBesideRoomTimeline: true)),
                    ],
                  ),
                ),
              ),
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

    return _region(
      shows: () => (_isSelecting, _status.isEncrypted, _attachments.canAdd),
      child: _buildContentColumn(context, chatFontScale),
      builder: (context, column) => BackScope(
        canPop: !_isSelecting,
        onBack: _messageActions.selection.clear,
        child: LinkPreviewScope(
          roomId: widget.roomId,
          asksHomeserver: switch (_status.isEncrypted) {
            final isEncrypted? => settings.linkPreviewsIn(
              encrypted: isEncrypted,
            ),
            null => null,
          },
          inEncryptedRooms: settings.linkPreviewsIn(encrypted: true),
          learnEncryption: _status.learnEncryption,
          child: Scaffold(
            resizeToAvoidBottomInset: true,
            backgroundColor: colorScheme.surface,
            body: AttachmentDropRegion(
              enabled: _attachments.canAdd && !_isSelecting,
              onDrop: _attachments.drop,
              child: Material(color: colorScheme.surface, child: column),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContentColumn(BuildContext context, double chatFontScale) {
    return Column(
      children: [
        _region(
          shows: () => (
            _isSelecting,
            _roomName,
            _status.joinedMembersCount,
            _status.allowsTakingPart,
            _timeline.canJumpToDate,
          ),
          // The selection's header counts what is selected.
          follows: _messageActions.selection,
          builder: (context, _) => _buildHeader(_isSelecting, chatFontScale),
        ),
        VoicePlaybackBar(
          shownRoomId: widget.roomId,
          shownThreadRootEventIds: {
            widget.threadRootEventId,
            if (widget.isBesideRoomTimeline) null,
            ?_sidePaneThreadRootEventId,
          },
        ),
        _region(
          shows: () => (_status.keyDownload, _status.isRetryingDecryption),
          builder: (context, _) => MotionReveal(
            child: switch (_status.keyDownload) {
              final keyDownload? => KeyDownloadBanner(
                result: keyDownload,
                isRetrying: _status.isRetryingDecryption,
                onRetry: _status.retryDecryption,
                onOpenEncryptionSettings: _openEncryptionSettings,
                onDismiss: _status.dismissKeyDownload,
              ),
              null => null,
            },
          ),
        ),
        _region(
          shows: () =>
              (_timeline.pinnedMessages, _timeline.pinnedBannerSelection),
          builder: (context, _) => MotionReveal(
            child: switch (_timeline.pinnedMessages) {
              final pinnedMessages?
                  when !_timeline.pinnedBannerSelection.isEmpty =>
                PinnedMessagesBanner(
                  roomId: widget.roomId,
                  pinnedMessages: pinnedMessages,
                  selection: _timeline.pinnedBannerSelection,
                  onTap: _timeline.showNextPinnedMessage,
                  onViewAll: () => unawaited(_timeline.openPinnedMessages()),
                ),
              _ => null,
            },
          ),
        ),
        if (!_isThread)
          KnockRequestsBanner(
            key: ValueKey('knock-requests-${widget.roomId}'),
            roomId: widget.roomId,
          ),
        Expanded(
          child: ChatBackgroundLayer(
            roomId: widget.roomId,
            child: _buildTimeline(chatFontScale),
          ),
        ),
        // Identity changes concern the whole room, which only its main
        // view follows.
        if (!_isThread)
          _region(
            shows: () => _isSelecting,
            builder: (context, _) => IdentityWarningBanner(
              key: ValueKey('identity-warnings-${widget.roomId}'),
              roomId: widget.roomId,
              isHidden: _isSelecting,
            ),
          ),
        _region(
          shows: () =>
              (_isSelecting, _status.successor, _status.lostMembership),
          builder: (context, _) => MotionReveal(
            alignment: Alignment.bottomCenter,
            child: _isSelecting
                ? null
                : switch ((_status.successor, _status.lostMembership)) {
                    (final successor?, _) => RoomReplacedBanner(
                      key: ValueKey('room-replaced-${widget.roomId}'),
                      roomId: widget.roomId,
                      successor: successor,
                    ),
                    (null, final membership?) => RoomLeftBanner(
                      key: ValueKey('room-left-${widget.roomId}'),
                      membership: membership,
                    ),
                    (null, null) => null,
                  },
          ),
        ),
        _buildComposeBar(chatFontScale),
      ],
    );
  }

  Widget _buildHeader(bool isSelecting, double chatFontScale) {
    return AnimatedSwitcher(
      duration: Motion.of(context).short4,
      child: isSelecting
          ? SelectionHeader(
              key: const ValueKey('selection-header'),
              selection: _messageActions.selection,
              onClose: _messageActions.selection.clear,
              onCopy: () => unawaited(_messageActions.copySelected()),
              onForward: () => unawaited(_messageActions.forwardSelected()),
              onDelete: () => unawaited(_messageActions.deleteSelected()),
            )
          : _isThread
          ? ThreadHeader(
              key: const ValueKey('thread-header'),
              roomName: _roomName,
              chatFontScale: chatFontScale,
              onBack: widget.onBack,
              backIcon: widget.backIcon,
            )
          : ChatHeader(
              key: const ValueKey('room-header'),
              roomId: widget.roomId,
              roomName: _roomName,
              directUserId: widget.directUserId,
              joinedMembersCount: _status.joinedMembersCount,
              chatFontScale: chatFontScale,
              onBack: widget.onBack,
              onSearch: () => unawaited(_timeline.openMessageSearch()),
              onOpenRoomDetails: _openRoomDetails,
              onOpenDirectUserProfile: switch (widget.directPartner) {
                final partner? => () => _openDirectPartnerProfile(partner),
                null => null,
              },
              onOpenChatBackground: _openChatBackground,
              onOpenThreads: () => unawaited(_openThreadsList()),
              onJumpToDate: _timeline.canJumpToDate
                  ? () => unawaited(_timeline.pickDateToJumpTo())
                  : null,
              onLeaveRoom: _onLeaveRoom,
              isLeaveRoomPending: widget.isLeaveRoomPending,
            ),
    );
  }

  /// The messages, or what stands in for them while there are none to
  /// show, under the buttons that jump through them.
  Widget _buildTimeline(double chatFontScale) {
    return _region(
      shows: () => (
        _timeline.hasOpenFailed && _timeline.messages.isEmpty,
        _timeline.isLoading,
        _timeline.hidesMessagesUntilPlaced,
      ),
      builder: (context, _) => LoadingTransition(
        child: _timeline.hasOpenFailed && _timeline.messages.isEmpty
            ? TimelineUnavailable(onRetry: _timeline.reopen)
            : _timeline.isLoading
            ? const DelayedProgressIndicator()
            : Stack(
                children: [
                  Visibility(
                    visible: !_timeline.hidesMessagesUntilPlaced,
                    maintainState: true,
                    maintainAnimation: true,
                    maintainSize: true,
                    child: LoadingTransition(
                      isLoading: _timeline.hidesMessagesUntilPlaced,
                      child: NotificationListener<Notification>(
                        onNotification: _timeline.handleListNotification,
                        child: _buildMessageList(chatFontScale),
                      ),
                    ),
                  ),
                  if (_timeline.hidesMessagesUntilPlaced)
                    const DelayedProgressIndicator(),
                  ..._buildJumpButtons(),
                ],
              ),
      ),
    );
  }

  Widget _buildMessageList(double chatFontScale) {
    return _region(
      follows: _messageParts,
      shows: () => (
        _status.typingUsers,
        _status.joinedMembersCount,
        _status.predecessor,
      ),
      builder: (context, _) => MemberProfilesScope(
        notifier: _members.profiles,
        child: MessageList(
          key: _timeline.messageListKey,
          unreadDividerMessageId: _timeline.unreadDividerMessageId,
          deletedRunHeaders: _timeline.deletedRunHeaders,
          revealedMessageIds: _timeline.revealedMessageIds,
          onToggleDeletedRun: _timeline.toggleDeletedRun,
          messages: _timeline.messages,
          replyTargets: _timeline.timelineMessages,
          extentRevision: _timeline.messageExtentRevision,
          messageRevision: _timeline.messageDataRevision,
          readReceiptsByMessageId: _members.readReceiptsByMessageId(
            _timeline.messages,
            messageRevision: _timeline.messageDataRevision,
            joinedMembersCount: _status.joinedMembersCount,
          ),
          typingUsers: _status.typingUsers,
          scrollController: _timeline.scrollController,
          history: (
            isLoading: _timeline.pagination.isLoadingPreviousMessages,
            hasMore: _timeline.pagination.hasMorePreviousMessages,
            hasFailed: _timeline.pagination.hasPreviousMessagesLoadFailed,
            onRetry: _timeline.pagination.retryPreviousMessages,
            onOpenPredecessor: switch (_status.predecessor) {
              final predecessor? when !_isThread => () => _openPredecessor(
                predecessor,
              ),
              _ => null,
            },
          ),
          rowInputs: (
            roomId: widget.roomId,
            threadRootEventId: widget.threadRootEventId,
            focusedEventId: _timeline.focusedTimeline?.focusedEventId,
            chatFontScale: chatFontScale,
            timelineGeneration: _timeline.generation,
            interactionRevision: _messageActions.interactionRevision,
            selection: _messageActions.selection,
            dissolveCaptures: _timeline.dissolveCaptures,
            actions: _messageActions.rowActions,
          ),
          dissolvingMessages: _timeline.dissolvingMessages,
          enteringMessageId: _timeline.enteringMessageId,
        ),
      ),
    );
  }

  List<Widget> _buildJumpButtons() => [
    _region(
      shows: () => (
        _timeline.showJumpToBottomButton,
        _timeline.newMessageCount,
        _timeline.isFocused,
      ),
      builder: (context, _) => PositionedDirectional(
        end: jumpButtonGap,
        bottom: jumpButtonGap,
        child: JumpToBottomButton(
          isShown: _timeline.showJumpToBottomButton,
          newMessageCount: _timeline.newMessageCount,
          heroTag:
              'jump-to-bottom-${widget.roomId}-${widget.threadRootEventId}',
          tooltip: _timeline.isFocused
              ? context.l10n.chatRoomJumpToLatest
              : context.l10n.chatRoomScrollToBottom,
          onPressed: _timeline.jumpToBottom,
        ),
      ),
    ),
    _region(
      shows: () => _timeline.hasReturnPoints,
      builder: (context, _) => PositionedDirectional(
        end: jumpButtonGap,
        bottom: jumpButtonGap + jumpButtonStep,
        child: JumpBackButton(
          isShown: _timeline.hasReturnPoints,
          heroTag: 'jump-back-${widget.roomId}-${widget.threadRootEventId}',
          onPressed: _timeline.returnToPreviousPoint,
        ),
      ),
    ),
    _region(
      shows: () => (
        _timeline.pendingMentionEventIds.length,
        _timeline.showJumpToBottomButton,
        _timeline.hasReturnPoints,
      ),
      builder: (context, _) => UnreadMentionsButton(
        count: _timeline.pendingMentionEventIds.length,
        buttonsBelow:
            (_timeline.showJumpToBottomButton ? 1 : 0) +
            (_timeline.hasReturnPoints ? 1 : 0),
        heroTag: 'unread-mentions-${widget.roomId}',
        onPressed: _timeline.jumpToNextUnreadMention,
      ),
    ),
  ];

  Widget _buildComposeBar(double chatFontScale) {
    // Kept mounted while hidden so a half-written draft, reply or voice
    // recording survives a round trip through selection mode. It closes in
    // step with the header turning into the selection's.
    return _region(
      shows: () => (_isSelecting, _status.isClosedToSending),
      builder: (context, composeBar) => MotionCollapse(
        isShown: !_isSelecting && !_status.isClosedToSending,
        duration: Motion.of(context).short4,
        child: composeBar!,
      ),
      child: _region(
        follows: _composeParts,
        builder: (context, _) => ComposeBar(
          composer: _composer,
          attachments: _attachments,
          voiceRecorder: _voiceRecorder,
          onCreatePoll: _messageActions.createPoll,
          hintText: _isThread
              ? context.l10n.composeThreadReplyHint
              : context.l10n.composeMessageHint,
          chatFontScale: chatFontScale,
        ),
      ),
    );
  }
}

/// A side pane that has been closed, kept while it slides out.
typedef _ClosingThreadPane = ({
  GlobalKey key,
  String rootEventId,
  String? jumpEventId,
});
