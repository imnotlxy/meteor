import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meta/meta.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/composer/attachment_send_sheet.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/account_scope.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/incoming_shares.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:record_platform_interface/record_platform_interface.dart';

import 'fake_timeline.dart';

/// A failure a part reported through [FakeChatRoomEffects].
typedef ReportedFailure = ({
  RoomFailure failure,
  HubException? error,
  String? details,
});

/// A notice a part showed through [FakeChatRoomEffects].
typedef ShownNotice = ({RoomNotice notice, int count});

/// A profile a part opened through [FakeChatRoomEffects].
typedef OpenedProfile = ({
  String userId,
  String displayName,
  String? avatarUrl,
  bool Function() isFromDirectChat,
});

/// A format a part asked [FakeChatRoomEffects] to apply to a text field.
typedef FormatRequest = ({
  FormattingTextEditingController controller,
  FormatAction action,
  FocusNode focusNode,
});

/// What the user picked in the preview of attachments: the fake sends or
/// edits them through the callbacks the preview would call.
typedef AttachmentPreview = Future<void> Function(
  List<PendingAttachment> attachments, {
  required String? replyingToName,
  required AttachmentSender onSend,
  required AttachmentImageEditor onEditImage,
});

/// Stands in for the page a chat room's parts ask things of, so that the
/// parts run without widgets. What the user would answer is set on it
/// before a part asks, and what the parts asked for is kept in [asked], by
/// the name of the method, and in the lists of reports.
class FakeChatRoomEffects implements ChatRoomEffects {
  final List<String> asked = [];
  final List<ReportedFailure> failures = [];
  final List<ShownNotice> notices = [];

  /// The reports of [failures] and [notices] that were asked for through
  /// [lastingReports], which reach the user after the page has gone.
  int lastingReportCount = 0;

  @override
  void reportFailure(
    RoomFailure failure, {
    HubException? error,
    String? details,
  }) => failures.add((failure: failure, error: error, details: details));

  @override
  void showNotice(RoomNotice notice, {int count = 1}) =>
      notices.add((notice: notice, count: count));

  @override
  RoomReports get lastingReports => _LastingReports(this);

  ({int total, int failed})? deletionFailures;

  @override
  void reportDeletionFailures({required int total, required int failed}) =>
      deletionFailures = (total: total, failed: failed);

  final List<String> forwardSummaries = [];

  @override
  void showForwardSummary(String summary) => forwardSummaries.add(summary);

  final List<ChatMessage> announcedReplyTargets = [];

  @override
  void announceReplyTarget(ChatMessage message) =>
      announcedReplyTargets.add(message);

  final List<({String rootEventId, bool focusComposer, String? jumpToEventId})>
  openedThreads = [];

  @override
  void openThread(
    String rootEventId, {
    bool focusComposer = false,
    String? jumpToEventId,
  }) => openedThreads.add((
    rootEventId: rootEventId,
    focusComposer: focusComposer,
    jumpToEventId: jumpToEventId,
  ));

  final List<ChatSoundCue> soundCues = [];

  @override
  void cueChatSound(ChatSoundCue cue) => soundCues.add(cue);

  @override
  String mediaFilterLabel = 'Photos and videos';

  AttachmentPreview? onPreviewAttachments;
  final List<List<PendingAttachment>> previewedAttachments = [];
  final List<String?> previewReplyNames = [];

  @override
  Future<void> previewAttachments(
    List<PendingAttachment> attachments, {
    required String? replyingToName,
    required AttachmentSender onSend,
    required AttachmentImageEditor onEditImage,
  }) async {
    previewedAttachments.add(attachments);
    previewReplyNames.add(replyingToName);
    await onPreviewAttachments?.call(
      attachments,
      replyingToName: replyingToName,
      onSend: onSend,
      onEditImage: onEditImage,
    );
  }

  ImageEditorResult? editedImage;
  final List<Uint8List> editedImageSources = [];

  @override
  Future<ImageEditorResult?> editImage(Uint8List bytes) async {
    editedImageSources.add(bytes);
    return editedImage;
  }

  MessageEnterAction? enterAction = MessageEnterAction.send;

  final List<KeyEvent> enterEvents = [];

  @override
  MessageEnterAction? enterActionFor(KeyEvent event) {
    enterEvents.add(event);
    return enterAction;
  }

  @override
  bool treatsMessagesAsMarkdown = true;

  @override
  EmojiSkinTone emojiSkinTone = EmojiSkinTone.none;

  final List<FormatRequest> formatRequests = [];

  List<FormatAction> get appliedFormats => [
    for (final request in formatRequests) request.action,
  ];

  @override
  Future<void> applyFormat(
    FormattingTextEditingController controller,
    FormatAction action, {
    required FocusNode focusNode,
  }) async => formatRequests.add((
    controller: controller,
    action: action,
    focusNode: focusNode,
  ));

  ImagePackSelection? imagePackSelection;
  bool? couldSendStickers;

  @override
  Future<ImagePackSelection?> pickFromImagePacks({
    required bool Function() canSendStickers,
  }) async {
    asked.add('pickFromImagePacks');
    couldSendStickers = canSendStickers();
    return imagePackSelection;
  }

  @override
  String unknownSenderName = 'Someone';

  @override
  String messageNotLoadedText = 'Message not loaded';

  final List<MessagePreview> describedPreviews = [];

  @override
  String describePreview(MessagePreview preview) {
    describedPreviews.add(preview);
    return 'preview';
  }

  @override
  String sendFailureText(HubException error, {required bool isEdit}) =>
      '${isEdit ? 'edit' : 'send'} failed: ${error.details}';

  @override
  bool isOnTopRoute = true;

  @override
  String saveLabel = 'Save';

  @override
  String privateReplyQuoteHeader(String senderName, String roomName) =>
      '$senderName in $roomName';

  /// The messages whose text was empty, so that [previewTextOf] stood for
  /// them.
  final List<ChatMessage> messagesStoodFor = [];

  @override
  String previewTextOf(ChatMessage message) {
    messagesStoodFor.add(message);
    return 'a message';
  }

  /// The profiles the parts opened. A profile asks [OpenedProfile.
  /// isFromDirectChat] each time it builds, and so may a test.
  final List<OpenedProfile> profiles = [];

  List<String> get openedProfiles => [
    for (final profile in profiles) profile.userId,
  ];

  @override
  void openUserProfile({
    required String userId,
    required String displayName,
    required String? avatarUrl,
    required bool Function() isFromDirectChat,
  }) => profiles.add((
    userId: userId,
    displayName: displayName,
    avatarUrl: avatarUrl,
    isFromDirectChat: isFromDirectChat,
  ));

  final List<
    ({
      List<GalleryImageItem> images,
      int initialIndex,
      GalleryThumbnails thumbnails,
    })
  >
  openedGalleries = [];

  @override
  void openImageGallery(
    List<GalleryImageItem> images, {
    required int initialIndex,
    required GalleryThumbnails thumbnails,
  }) => openedGalleries.add((
    images: images,
    initialIndex: initialIndex,
    thumbnails: thumbnails,
  ));

  bool confirmsEndPoll = true;

  @override
  Future<bool> confirmEndPoll() async {
    asked.add('confirmEndPoll');
    return confirmsEndPoll;
  }

  PollDraft? pollToCreate;

  @override
  Future<PollDraft?> createPoll({
    required Future<void> Function(PollDraft draft) onSend,
  }) async {
    asked.add('createPoll');
    final poll = pollToCreate;
    if (poll != null) {
      await onSend(poll);
    }
    return poll;
  }

  PollDraft? pollEdit;

  /// The polls the dialog for editing one was given to follow.
  final List<ValueListenable<ChatPoll?>> editedPolls = [];

  @override
  Future<void> editPoll({
    required ValueListenable<ChatPoll?> poll,
    required Future<PollEditOutcome> Function(PollDraft draft) onSave,
  }) async {
    asked.add('editPoll');
    editedPolls.add(poll);
    if (pollEdit case final edit?) {
      await onSave(edit);
    }
  }

  String? forwardSummary;
  final List<List<ChatMessage>> forwarded = [];

  @override
  Future<String?> forwardMessages(List<ChatMessage> messages) async {
    forwarded.add(messages);
    return forwardSummary;
  }

  bool confirmsDeletion = true;
  final List<int> deletionCounts = [];

  /// Holds back the answer of [confirmDeletion] until completed.
  Completer<void>? deletionGate;

  @override
  Future<bool> confirmDeletion({int count = 1}) async {
    deletionCounts.add(count);
    await deletionGate?.future;
    return confirmsDeletion;
  }

  String? reportReason;

  @override
  Future<String?> askReportReason() async {
    asked.add('askReportReason');
    return reportReason;
  }

  /// The user to open the profile of from the edit history, if any.
  String? profileOpenedFromEditHistory;
  MessageEditHistory? shownEditHistory;

  /// For each edit history shown, the message whose own edit is still on
  /// its way, if it has one.
  final List<ChatMessage?> pendingEditsOfShownHistories = [];

  @override
  Future<void> showEditHistory({
    required ChatMessage? pendingEdit,
    required Future<MessageEditHistory> Function() load,
    required ValueChanged<String> onOpenProfile,
  }) async {
    asked.add('showEditHistory');
    pendingEditsOfShownHistories.add(pendingEdit);
    shownEditHistory = await load();
    if (profileOpenedFromEditHistory case final userId?) {
      onOpenProfile(userId);
    }
  }

  final List<String> shownEventSources = [];

  @override
  Future<void> showEventSource(String eventId) async =>
      shownEventSources.add(eventId);

  /// What the user does with the text shown for selecting: copy all of it,
  /// or reply with the given part.
  bool copiesAllSelectableText = false;
  String? repliesWithSelectedText;
  bool? couldReplyWithSelectedText;
  final List<ChatMessage> messagesShownForSelecting = [];

  @override
  Future<void> showTextSelection(
    ChatMessage message, {
    required VoidCallback onCopyAll,
    required ValueChanged<String>? onReply,
  }) async {
    asked.add('showTextSelection');
    messagesShownForSelecting.add(message);
    couldReplyWithSelectedText = onReply != null;
    if (copiesAllSelectableText) {
      onCopyAll();
    }
    if (repliesWithSelectedText case final text?) {
      onReply?.call(text);
    }
  }

  final List<ChatMessage> transcribed = [];

  @override
  Future<void> transcribeAudio(ChatMessage message) async =>
      transcribed.add(message);

  @override
  bool reducesMotion = false;

  @override
  Duration scrollToBottomDuration = const Duration(milliseconds: 200);

  @override
  double devicePixelRatio = 1;

  /// The search result the user picks, after [beforeSearchReturns] ran
  /// with what the search page asks of the timeline: to prepare a result
  /// it shows, and to drop the prepared one when the user searches on.
  ChatMessage? searchResult;
  Future<void> Function(
    Future<bool> Function(ChatMessage) prepareResult,
    VoidCallback discardPreparedResult,
  )?
  beforeSearchReturns;

  @override
  Future<ChatMessage?> searchMessages({
    required Future<bool> Function(ChatMessage message) prepareResult,
    required VoidCallback discardPreparedResult,
  }) async {
    asked.add('searchMessages');
    await beforeSearchReturns?.call(prepareResult, discardPreparedResult);
    return searchResult;
  }

  String? pickedPinnedEventId;
  final List<PinnedMessages> shownPinnedMessages = [];

  @override
  Future<String?> openPinnedMessages(PinnedMessages pinned) async {
    shownPinnedMessages.add(pinned);
    return pickedPinnedEventId;
  }

  DateTime? pickedDate;
  final List<({DateTime initialDate, DateTime firstDate, DateTime lastDate})>
  offeredDates = [];

  @override
  Future<DateTime?> pickDate({
    required DateTime initialDate,
    required DateTime firstDate,
    required DateTime lastDate,
  }) async {
    offeredDates.add((
      initialDate: initialDate,
      firstDate: firstDate,
      lastDate: lastDate,
    ));
    return pickedDate;
  }
}

class _LastingReports implements RoomReports {
  const _LastingReports(this._effects);

  final FakeChatRoomEffects _effects;

  @override
  void reportFailure(
    RoomFailure failure, {
    HubException? error,
    String? details,
  }) {
    _effects.lastingReportCount++;
    _effects.reportFailure(failure, error: error, details: details);
  }

  @override
  void showNotice(RoomNotice notice, {int count = 1}) {
    _effects.lastingReportCount++;
    _effects.showNotice(notice, count: count);
  }
}

/// A recorder plugin with no microphone, for the voice recorder every chat
/// room has to hold on to.
class SilentRecorder extends RecordPlatform {
  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      false;

  @override
  Future<void> cancel(String recorderId) async {}

  @override
  Future<void> dispose(String recorderId) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The parts of a chat room, opened the way the page opens them but with no
/// page: [effects] stand in for it and [live] is the room's timeline. They
/// are disposed when the test ends, unless the test does so itself. Until
/// then [recorder] stands in for the recorder plugin, a [SilentRecorder]
/// unless given.
ChatRoomParts openChatRoomParts({
  required FakeChatRoomEffects effects,
  FakeTimeline? live,
  ChatTimelineFactory? timelineFactory,
  String roomId = '!room:localhost',
  String? threadRootEventId,
  String? directUserId,
  DirectPartner? directPartner,
  MediaPicker mediaPicker = const SystemMediaPicker(),
  IncomingShares? shares,
  String? initialJumpEventId,
  bool showDeletedMessages = true,
  VoidCallback? onMessagesApplied,
  RecordPlatform? recorder,
  bool disposesAtEnd = true,
}) {
  final previousRecorder = RecordPlatform.instance;
  RecordPlatform.instance = recorder ?? SilentRecorder();
  addTearDown(() async {
    closeChatRoomParts();
    // The recorder's plugin is let go of in steps, which still need the
    // stand-in.
    await pumpEventQueue();
    RecordPlatform.instance = previousRecorder;
  });
  final liveTimeline = live ?? FakeTimeline();
  final parts = ChatRoomParts(
    account: AccountScope.forTesting,
    effects: effects,
    roomId: roomId,
    threadRootEventId: threadRootEventId,
    opened: (
      name: 'Room',
      joinedMembersCount: 2,
      successor: null,
      predecessor: null,
    ),
    directUserId: directUserId,
    directPartner: directPartner,
    timelineFactory:
        timelineFactory ??
        (roomId, {threadRootEventId, focusedEventId}) => liveTimeline,
    mediaPicker: mediaPicker,
    shares: shares ?? IncomingShares(channel: const MethodChannel('test/none')),
    onMessagesApplied: onMessagesApplied ?? () {},
  );
  parts.timeline
    ..start(initialJumpEventId: initialJumpEventId, unreadMentionsCount: 0)
    ..didChangeDependencies(
      isOnTopRoute: true,
      showDeletedMessages: showDeletedMessages,
      animateMessageDeletion: true,
    );
  parts.composer.didChangeDependencies(sendsTypingNotifications: true);
  parts.attachments.watchSharedFiles();
  if (disposesAtEnd) {
    _opened.add(parts);
  }
  return parts;
}

final List<ChatRoomParts> _opened = [];

/// Disposes the parts opened with [openChatRoomParts], for a test that
/// takes down what they use before it ends; they are disposed at the end
/// of the test otherwise.
void closeChatRoomParts() {
  for (final parts in _opened) {
    parts.dispose(keepTimelineOpen: false);
  }
  _opened.clear();
}

/// A [testWidgets] for parts opened with [openChatRoomParts], which pumps
/// frames but need not put up any widget. The parts are disposed as the
/// body ends, the way a page's are when its test takes the page down:
/// before the test checks that nothing is left running.
@isTest
void testChatRoomParts(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    try {
      await body(tester);
    } finally {
      closeChatRoomParts();
    }
  });
}
