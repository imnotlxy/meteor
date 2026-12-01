import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/semantics.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_preview.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/models/message_edit_history.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/composer/attachment_send_sheet.dart';
import 'package:meteor/pages/chat_room/composer/image_pack_picker.dart';
import 'package:meteor/pages/chat_room/create_poll_dialog.dart';
import 'package:meteor/pages/chat_room/event_source_page.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_route.dart';
import 'package:meteor/pages/chat_room/gallery/gallery_thumbnails.dart';
import 'package:meteor/pages/chat_room/gallery/image_gallery.dart';
import 'package:meteor/pages/chat_room/message_actions/text_selection_sheet.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/pages/chat_room/pinned/pinned_messages_page.dart';
import 'package:meteor/pages/forward_message_page.dart';
import 'package:meteor/pages/user_profile_page.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/chat_sounds.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:meteor/services/video_metadata.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/report_message_dialog.dart';
import 'package:meteor/widgets/route_on_top.dart';
import 'package:meteor/services/account_scope.dart';

/// The [ChatRoomEffects] of a chat room page: what its parts ask for
/// happens in the page's place on screen.
class ChatRoomPageEffects implements ChatRoomEffects {
  ChatRoomPageEffects(
    this.context, {
    required this.roomId,
    required this._readVideoMetadata,
    required this._openThread,
    required this._handleTwoPaneTransition,
    required this._cueChatSound,
  });

  final BuildContext context;
  final String roomId;
  final VideoMetadataRead _readVideoMetadata;
  final void Function(
    String rootEventId, {
    bool focusComposer,
    String? jumpToEventId,
  })
  _openThread;
  final VoidCallback _handleTwoPaneTransition;
  final void Function(ChatSoundCue cue) _cueChatSound;
  final ImagePicker _imagePicker = ImagePicker();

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
  void cueChatSound(ChatSoundCue cue) => _cueChatSound(cue);

  @override
  void announceReplyTarget(ChatMessage message) {
    final l10n = context.l10n;
    unawaited(
      SemanticsService.sendAnnouncement(
        View.of(context),
        l10n.chatRoomReplyTargetAnnouncement(
          message.senderName,
          message.previewText(l10n),
        ),
        Directionality.of(context),
      ),
    );
  }

  @override
  String get mediaFilterLabel => context.l10n.composeAttachMedia;

  @override
  Future<void> previewAttachments(
    List<PendingAttachment> attachments, {
    required String? replyingToName,
    required AttachmentSender onSend,
    required AttachmentImageEditor onEditImage,
  }) => showAttachmentSheet(
    context,
    AttachmentSendSheet(
      attachments: attachments,
      replyingToName: replyingToName,
      onSend: onSend,
      onEditImage: onEditImage,
      readVideoMetadata: _readVideoMetadata,
    ),
  );

  // The preview is a dialog on the root navigator; the editor goes above it.
  @override
  Future<ImageEditorResult?> editImage(Uint8List bytes) =>
      Navigator.of(context, rootNavigator: true).push<ImageEditorResult>(
        MaterialPageRoute(
          builder: (context) => ImageEditorPage(
            bytes: bytes,
            entryPoint: ImageEditorEntryPoint.attachment,
          ),
        ),
      );

  _Reports get _reports =>
      _Reports(ScaffoldMessenger.of(context), context.l10n);

  @override
  RoomReports get lastingReports => _reports;

  @override
  void reportFailure(
    RoomFailure failure, {
    HubException? error,
    String? details,
  }) => _reports.reportFailure(failure, error: error, details: details);

  @override
  void showNotice(RoomNotice notice, {int count = 1}) =>
      _reports.showNotice(notice, count: count);

  @override
  void reportDeletionFailures({required int total, required int failed}) =>
      showErrorSnackBar(
        context,
        context.l10n.chatRoomMessagesDeleteFailed(total, failed),
        kind: ErrorVisibility.essential,
      );

  @override
  void showForwardSummary(String summary) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(summary)));

  @override
  bool get isOnTopRoute => isRouteOnTop(context);

  @override
  String get saveLabel => context.l10n.save;

  @override
  String privateReplyQuoteHeader(String senderName, String roomName) =>
      context.l10n.messagePrivateReplyQuoteHeader(senderName, roomName);

  @override
  String previewTextOf(ChatMessage message) =>
      message.previewText(context.l10n);

  @override
  void openUserProfile({
    required String userId,
    required String displayName,
    required String? avatarUrl,
    required bool Function() isFromDirectChat,
  }) {
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (context) => UserProfilePage(
          userId: userId,
          displayName: displayName,
          avatarUrl: avatarUrl,
          sourceRoomId: roomId,
          fromDirectChat: isFromDirectChat(),
        ),
      ),
    );
  }

  @override
  void openImageGallery(
    List<GalleryImageItem> images, {
    required int initialIndex,
    required GalleryThumbnails thumbnails,
  }) {
    unawaited(
      // Media fills the window, not the detail pane the room may be in.
      Navigator.of(context, rootNavigator: true)
          .push(
            GalleryRoute<void>(
              motion: Motion.of(context),
              thumbnails: thumbnails,
              builder: (context) => ImageGalleryPage(
                roomId: roomId,
                images: images,
                initialIndex: initialIndex,
                onSaveEditedImage: (bytes) =>
                    saveEditedGalleryImage(context, bytes),
              ),
            ),
          )
          .then((_) {
            if (context.mounted) {
              _handleTwoPaneTransition();
            }
          }),
    );
  }

  @override
  Future<bool> confirmEndPoll() async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(context.l10n.chatRoomEndPollTitle),
          content: Text(context.l10n.chatRoomEndPollMessage),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(context.l10n.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(context.l10n.chatRoomEndPoll),
            ),
          ],
        ),
      ) ??
      false;

  @override
  Future<PollDraft?> createPoll({
    required Future<void> Function(PollDraft draft) onSend,
  }) => showCreatePollDialog(context, onSend: onSend);

  @override
  Future<void> editPoll({
    required ValueListenable<ChatPoll?> poll,
    required Future<PollEditOutcome> Function(PollDraft draft) onSave,
  }) => showEditPollDialog(context, poll: poll, onSave: onSave);

  @override
  Future<String?> forwardMessages(List<ChatMessage> messages) =>
      showForwardMessagePage(context, sourceRoomId: roomId, messages: messages);

  @override
  Future<bool> confirmDeletion({int count = 1}) async =>
      await showDialog<bool>(
        context: context,
        builder: (dialogContext) => DeleteMessageDialog(count: count),
      ) ??
      false;

  @override
  Future<String?> askReportReason() => showReportMessageDialog(context);

  @override
  Future<void> showEditHistory({
    required ChatMessage? pendingEdit,
    required Future<MessageEditHistory> Function() load,
    required ValueChanged<String> onOpenProfile,
  }) => showMessageEditHistory(
    context,
    pendingEdit: pendingEdit,
    load: load,
    onMentionTap: (userId) {
      Navigator.of(context).pop();
      onOpenProfile(userId);
    },
  );

  @override
  Future<void> showEventSource(String eventId) => Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => EventSourcePage(roomId: roomId, eventId: eventId),
    ),
  );

  @override
  Future<void> showTextSelection(
    ChatMessage message, {
    required VoidCallback onCopyAll,
    required ValueChanged<String>? onReply,
  }) => showMessageTextSelectionSheet(
    context,
    message,
    onCopyAll: onCopyAll,
    onReply: onReply,
  );

  @override
  Future<void> transcribeAudio(ChatMessage message) =>
      MessageAudioTranscriptionRepository.instance.transcribe(
        roomId: roomId,
        message: message,
        settings: AppSettingsScope.maybeRead(context),
      );

  @override
  MessageEnterAction? enterActionFor(KeyEvent event) =>
      messageEnterActionIn(context, event);

  @override
  bool get treatsMessagesAsMarkdown =>
      AppSettingsScope.of(context).treatMessagesAsMarkdown;

  @override
  EmojiSkinTone get emojiSkinTone => AppSettingsScope.of(context).emojiSkinTone;

  @override
  Future<void> applyFormat(
    FormattingTextEditingController controller,
    FormatAction action, {
    required FocusNode focusNode,
  }) => applyFormatAction(context, controller, action, focusNode: focusNode);

  @override
  Future<ImagePackSelection?> pickFromImagePacks({
    required bool Function() canSendStickers,
  }) => showModalBottomSheet<ImagePackSelection>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    useSafeArea: true,
    builder: (context) => ImagePackPickerSheet(
      roomId: roomId,
      imagePicker: _imagePicker,
      canSendStickers: canSendStickers(),
    ),
  );

  @override
  String get unknownSenderName => context.l10n.composeDraftTargetSender;

  @override
  String get messageNotLoadedText => context.l10n.messageNotLoaded;

  @override
  String describePreview(MessagePreview preview) =>
      preview.describe(context.l10n);

  @override
  String sendFailureText(HubException error, {required bool isEdit}) =>
      hubErrorMessage(
        context.l10n,
        isEdit
            ? context.l10n.chatRoomEditMessageFailed
            : context.l10n.chatRoomSendMessageFailed,
        error,
      );

  @override
  bool get reducesMotion => MediaQuery.disableAnimationsOf(context);

  @override
  Duration get scrollToBottomDuration => Motion.of(context).short4;

  @override
  double get devicePixelRatio => MediaQuery.devicePixelRatioOf(context);

  @override
  Future<ChatMessage?> searchMessages({
    required Future<bool> Function(ChatMessage message) prepareResult,
    required VoidCallback discardPreparedResult,
  }) => Navigator.of(context).push<ChatMessage>(
    MaterialPageRoute(
      builder: (context) => RoomMessageSearchPage(
        roomId: roomId,
        isRoomEncrypted: (roomId) async =>
            (await context.account.hub.roomDetails(roomId)).isEncrypted,
        loadIndexCoverage: context.account.hub.searchIndexCoverage,
        indexCoverageChanges: context.account.events.searchIndexCoverage,
        prepareResult: prepareResult,
        discardPreparedResult: discardPreparedResult,
      ),
    ),
  );

  @override
  Future<String?> openPinnedMessages(PinnedMessages pinned) =>
      Navigator.of(context).push<String>(
        MaterialPageRoute(
          builder: (context) =>
              PinnedMessagesPage(roomId: roomId, initialPinnedMessages: pinned),
        ),
      );

  @override
  Future<DateTime?> pickDate({
    required DateTime initialDate,
    required DateTime firstDate,
    required DateTime lastDate,
  }) => showDatePicker(
    context: context,
    initialDate: initialDate,
    firstDate: firstDate,
    lastDate: lastDate,
    confirmText: context.l10n.chatRoomJumpToDateConfirm,
  );
}

/// Reports to a messenger in the words of a language, both as they were
/// when a part asked for them.
class _Reports implements RoomReports {
  const _Reports(this._messenger, this._l10n);

  final ScaffoldMessengerState _messenger;
  final AppLocalizations _l10n;

  @override
  void reportFailure(
    RoomFailure failure, {
    HubException? error,
    String? details,
  }) {
    final message = _failureText(_l10n, failure);
    if (error != null) {
      showHubErrorSnackBarOn(
        _messenger,
        message,
        error,
        kind: failure.visibility,
      );
    } else {
      showErrorSnackBarOn(
        _messenger,
        message,
        details: details,
        kind: failure.visibility,
      );
    }
  }

  @override
  void showNotice(RoomNotice notice, {int count = 1}) {
    _messenger.showSnackBar(
      SnackBar(content: Text(_noticeText(_l10n, notice, count))),
    );
  }
}

String _noticeText(AppLocalizations l10n, RoomNotice notice, int count) =>
    switch (notice) {
      RoomNotice.messageCopied => l10n.messageCopied,
      RoomNotice.messagesCopied => l10n.chatRoomMessagesCopied(count),
      RoomNotice.messagesDeleted => l10n.chatRoomMessagesDeleted(count),
      RoomNotice.addedToStickers => l10n.messageAddedToStickers,
      RoomNotice.permalinkCopied => l10n.permalinkCopied,
      RoomNotice.messageReported => l10n.messageReported,
      RoomNotice.jumpToDateUnsupported => l10n.chatRoomJumpToDateUnsupported,
    };

String _failureText(AppLocalizations l10n, RoomFailure failure) =>
    switch (failure) {
      RoomFailure.microphonePermissionRequired =>
        l10n.chatRoomMicrophonePermissionRequired,
      RoomFailure.startRecording => l10n.chatRoomStartRecordingFailed,
      RoomFailure.recordingTooShort => l10n.chatRoomRecordingTooShort,
      RoomFailure.continueRecording => l10n.chatRoomContinueRecordingFailed,
      RoomFailure.sendRecording => l10n.chatRoomSendRecordingFailed,
      RoomFailure.reaction => l10n.chatRoomReactionFailed,
      RoomFailure.vote => l10n.chatRoomVoteFailed,
      RoomFailure.endPoll => l10n.chatRoomEndPollFailed,
      RoomFailure.deleteMessage => l10n.messageDeleteFailed,
      RoomFailure.resendMessage => l10n.messageResendFailed,
      RoomFailure.discardMessage => l10n.messageDiscardFailed,
      RoomFailure.addToStickers => l10n.messageAddToStickersFailed,
      RoomFailure.pinMessage => l10n.messagePinFailed,
      RoomFailure.unpinMessage => l10n.messageUnpinFailed,
      RoomFailure.saveImage => l10n.chatRoomSaveImageFailed,
      RoomFailure.copyImage => l10n.messageImageCopyFailed,
      RoomFailure.createDirectChat => l10n.newDirectChatCreateFailed,
      RoomFailure.copyPermalink => l10n.permalinkCopyFailed,
      RoomFailure.reportMessage => l10n.messageReportFailed,
      RoomFailure.sendSticker => l10n.chatRoomSendStickerFailed,
      RoomFailure.loadPreviousMessages => l10n.chatRoomLoadPreviousFailed,
      RoomFailure.loadNewerMessages => l10n.chatRoomLoadNewerFailed,
      RoomFailure.jumpTargetUnavailable => l10n.chatRoomJumpTargetUnavailable,
      RoomFailure.openTimeline => l10n.chatRoomOpenTimelineFailed,
      RoomFailure.markAsRead => l10n.chatRoomMarkAsReadFailed,
      RoomFailure.jumpToDate => l10n.chatRoomJumpToDateFailed,
    };
