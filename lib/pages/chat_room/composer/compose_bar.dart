/// The compose bar at the bottom of a chat, with its reply and edit banners,
/// suggestions and voice recording controls.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/pages/chat_room/composer_completion.dart';
import 'package:meteor/pages/chat_room/emoji_completion.dart';
import 'package:meteor/pages/chat_room/emoji_picker.dart';
import 'package:meteor/pages/chat_room/mention_suggestion.dart';
import 'package:meteor/services/attachments/media_picker.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/slash_commands.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/attachment_paste_actions.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/video_thumbnail.dart';
import 'package:meteor/widgets/min_tap_target.dart';
import 'package:meteor/widgets/mxc_image.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/pages/chat_room/chat_text_style.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/composer/attachment_send_sheet.dart';
import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/composer_attachments.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/motion_animated_size.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/motion_switcher.dart';

part 'compose_voice_recording.dart';

/// Built from the parts of the page that hold what it shows: what is being
/// written, the attachments being prepared and the voice recording. Whoever
/// builds it builds it again when one of them changed.
class ComposeBar extends StatelessWidget {
  final ChatComposer composer;
  final ComposerAttachments attachments;
  final VoiceRecorder voiceRecorder;
  final Future<void> Function() onCreatePoll;
  final String hintText;
  final double chatFontScale;

  const ComposeBar({
    super.key,
    required this.composer,
    required this.attachments,
    required this.voiceRecorder,
    required this.onCreatePoll,
    required this.hintText,
    required this.chatFontScale,
  });

  FormattingTextEditingController get textController => composer.textController;
  FocusNode get focusNode => composer.inputFocusNode;
  UndoHistoryController get undoController => composer.undoController;
  bool get isPreparingAttachments => attachments.isPreparing;
  AttachmentFailure? get attachmentFailure => attachments.failure;
  VoidCallback get onDismissAttachmentFailure => attachments.dismissFailure;
  String? get sendFailure => composer.sendFailure;
  VoiceComposer get voice => voiceRecorder.composer;
  ChatMessage? get replyingToMessage => composer.replyingToMessage;
  ChatMessage? get editingMessage => composer.editingMessage;
  ComposerCompletion<Object, MentionSuggestion> get mentions =>
      composer.mentions;
  ValueChanged<MentionSuggestion> get onSelectMention => composer.selectMention;
  ComposerCompletion<Object, EmojiSuggestion> get emoji => composer.emoji;
  ValueChanged<EmojiSuggestion> get onSelectEmoji => composer.selectEmoji;
  ComposerCompletion<Object, SlashCommand> get commands => composer.commands;
  ValueChanged<SlashCommand> get onSelectCommand => composer.selectCommand;
  ValueChanged<FormatAction> get onFormatAction => composer.applyFormat;
  VoidCallback get onSend => composer.submit;
  Future<void> Function() get onPickMedia => attachments.pickMedia;
  Future<void> Function() get onCaptureMedia => attachments.captureMedia;
  Future<void> Function() get onTakePhoto => attachments.takePhoto;
  Future<void> Function() get onRecordVideo => attachments.recordVideo;
  Future<void> Function() get onPickFile => attachments.pickAndSendFile;
  Future<bool> Function()? get onPasteAttachments =>
      AttachmentTransfer.instance.supportsClipboard ? attachments.paste : null;

  /// Takes images a keyboard inserts, e.g. from its clipboard.
  ValueChanged<KeyboardInsertedContent>? get onInsertContent =>
      attachments.insertKeyboardContent;
  VoidCallback get onOpenImagePacks => composer.openImagePackPicker;
  VoidCallback get onCancelReply => composer.cancelReply;
  VoidCallback get onCancelEdit => composer.cancelEdit;

  /// Set while an edit whose send failed waits in the edit slot.
  VoidCallback? get onResumePendingEdit =>
      composer.isShowingPendingEdit ? composer.resumePendingEdit : null;

  /// The suggestions for what is typed at the cursor, if there are any.
  Widget? _suggestionList() {
    if (commands.isShown) {
      return _ComposerSuggestionList(
        suggestions: commands.suggestions,
        highlightedIndex: commands.highlightedIndex,
        itemBuilder: (context, command, isHighlighted) =>
            _CommandSuggestionItem(
              command: command,
              isHighlighted: isHighlighted,
              onTap: () => onSelectCommand(command),
            ),
      );
    }
    if (emoji.isShown) {
      return _ComposerSuggestionList(
        suggestions: emoji.suggestions,
        highlightedIndex: emoji.highlightedIndex,
        itemBuilder: (context, suggestion, isHighlighted) =>
            _EmojiSuggestionItem(
              suggestion: suggestion,
              isHighlighted: isHighlighted,
              onTap: () => onSelectEmoji(suggestion),
            ),
      );
    }
    if (mentions.isShown) {
      return _ComposerSuggestionList(
        suggestions: mentions.suggestions,
        highlightedIndex: mentions.highlightedIndex,
        itemBuilder: (context, suggestion, isHighlighted) =>
            switch (suggestion) {
              RoomMentionSuggestion() => _RoomMentionSuggestionItem(
                isHighlighted: isHighlighted,
                onTap: () => onSelectMention(suggestion),
              ),
              MemberMentionSuggestion(:final member) => _MentionSuggestionItem(
                member: member,
                isHighlighted: isHighlighted,
                onTap: () => onSelectMention(suggestion),
              ),
            },
      );
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return ColoredBox(
      color: colorScheme.surface,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _ComposerSuggestions(suggestions: _suggestionList()),
              MotionReveal(
                pace: RevealPace.strip,
                alignment: Alignment.bottomCenter,
                child: switch (attachmentFailure) {
                  final failure? => Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: _AttachmentFailureBanner(
                      failure: failure,
                      onDismiss: onDismissAttachmentFailure,
                    ),
                  ),
                  null => null,
                },
              ),
              MotionReveal(
                pace: RevealPace.strip,
                alignment: Alignment.bottomCenter,
                child: switch (sendFailure) {
                  final failure? => Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Semantics(
                      liveRegion: true,
                      child: InlineError(failure),
                    ),
                  ),
                  null => null,
                },
              ),
              if (onResumePendingEdit case final onResume?
                  when editingMessage == null) ...[
                _PendingEditBanner(onPressed: onResume),
              ],
              MotionReveal(
                pace: RevealPace.strip,
                alignment: Alignment.bottomCenter,
                child: switch ((editingMessage, replyingToMessage)) {
                  (final message?, _) => _ComposeModePreviewStrip(
                    message: message,
                    mode: _ComposeMode.edit,
                    chatFontScale: chatFontScale,
                    onCancel: onCancelEdit,
                  ),
                  (null, final message?) => _ComposeModePreviewStrip(
                    message: message,
                    mode: _ComposeMode.reply,
                    chatFontScale: chatFontScale,
                    onCancel: onCancelReply,
                  ),
                  (null, null) => null,
                },
              ),
              _ComposeFormattingToolbar(
                textController: textController,
                focusNode: focusNode,
                onFormatAction: onFormatAction,
              ),
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _AttachmentButton(
                    isPreparingAttachments: isPreparingAttachments,
                    isEditing: editingMessage != null,
                    hasVoiceRecordingState: voice.isBusy,
                    onPickMedia: onPickMedia,
                    onCaptureMedia: onCaptureMedia,
                    onTakePhoto: onTakePhoto,
                    onRecordVideo: onRecordVideo,
                    onPickFile: onPickFile,
                    onCreatePoll: onCreatePoll,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _ComposeInputField(
                      textController: textController,
                      focusNode: focusNode,
                      undoController: undoController,
                      voice: voice,
                      isEditing: editingMessage != null,
                      isEditingAttachment:
                          editingMessage?.hasAttachment ?? false,
                      hintText: hintText,
                      chatFontScale: chatFontScale,
                      onFormatAction: onFormatAction,
                      onSend: onSend,
                      onPasteAttachments: onPasteAttachments,
                      onInsertContent: onInsertContent,
                      onOpenImagePacks: onOpenImagePacks,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Desktop-only formatting toggles that slide in above the composer while
/// text in it is selected; touch platforms use the selection menu instead.
class _ComposeFormattingToolbar extends StatelessWidget {
  final FormattingTextEditingController textController;
  final FocusNode focusNode;
  final ValueChanged<FormatAction> onFormatAction;

  const _ComposeFormattingToolbar({
    required this.textController,
    required this.focusNode,
    required this.onFormatAction,
  });

  @override
  Widget build(BuildContext context) {
    if (!isDesktopPlatform(Theme.of(context).platform)) {
      return const SizedBox.shrink();
    }

    return ListenableBuilder(
      listenable: Listenable.merge([textController, focusNode]),
      builder: (context, _) {
        final isVisible =
            focusNode.hasFocus && textController.hasFormattableSelection;
        return MotionAnimatedSize(
          duration: Motion.of(context).short3,
          alignment: Alignment.bottomCenter,
          child: isVisible
              ? Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: FormattingToolbar(
                      controller: textController,
                      onAction: onFormatAction,
                    ),
                  ),
                )
              : const SizedBox(width: double.infinity),
        );
      },
    );
  }
}

enum _ComposeMode { reply, edit }

@visibleForTesting
Widget composeReplyPreviewForTesting({
  required ChatMessage message,
  required VoidCallback onCancel,
}) => _ComposeModePreview(
  message: message,
  mode: _ComposeMode.reply,
  chatFontScale: 1,
  onCancel: onCancel,
);

@visibleForTesting
Widget pendingEditBannerForTesting({required VoidCallback onPressed}) =>
    _PendingEditBanner(onPressed: onPressed);

@visibleForTesting
Widget pendingVoiceControlsForTesting({
  required Color color,
  required VoidCallback onTogglePlayback,
  required VoidCallback onClear,
}) => _PendingVoiceRecordingControls(
  state: const _PendingVoicePlaybackState(
    isActive: false,
    isPlaying: false,
    isLoading: false,
    hasError: false,
    position: Duration.zero,
    bufferedPosition: Duration.zero,
    duration: Duration(seconds: 3),
  ),
  foreground: color,
  subtleForeground: color,
  buttonBackground: color,
  buttonForeground: color,
  clearButtonForeground: color,
  onTogglePlayback: onTogglePlayback,
  onSeek: (_) {},
  onClear: onClear,
);

/// The preview above the input, which fades over to the next one when the
/// user turns to another message while it is open.
class _ComposeModePreviewStrip extends StatelessWidget {
  final ChatMessage message;
  final _ComposeMode mode;
  final double chatFontScale;
  final VoidCallback onCancel;

  const _ComposeModePreviewStrip({
    required this.message,
    required this.mode,
    required this.chatFontScale,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: MotionSwitcher(
        duration: Motion.of(context).short2,
        child: _ComposeModePreview(
          key: ValueKey((mode, message.id)),
          message: message,
          mode: mode,
          chatFontScale: chatFontScale,
          onCancel: onCancel,
        ),
      ),
    );
  }
}

class _ComposeModePreview extends StatelessWidget {
  static const double _cancelButtonWidth = 34;
  static const double _cancelButtonEndInset = 6;

  final ChatMessage message;
  final _ComposeMode mode;
  final double chatFontScale;
  final VoidCallback onCancel;

  const _ComposeModePreview({
    super.key,
    required this.message,
    required this.mode,
    required this.chatFontScale,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final isEditing = mode == _ComposeMode.edit;
    final accentColor = isEditing ? colorScheme.tertiary : colorScheme.primary;
    final icon = isEditing ? Icons.edit_rounded : Icons.reply_rounded;
    final l10n = context.l10n;
    final title = isEditing
        ? (message.hasAttachment
              ? l10n.composeEditingCaption
              : l10n.composeEditingMessage)
        : l10n.composeReplyingTo(message.senderName);
    final tooltip = isEditing
        ? l10n.composeCancelEdit
        : l10n.composeCancelReply;

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              12,
              10,
              _cancelButtonEndInset + _cancelButtonWidth,
              10,
            ),
            child: Row(
              children: [
                Container(
                  width: 3,
                  height: 38,
                  decoration: BoxDecoration(
                    color: accentColor,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                const SizedBox(width: 10),
                Icon(icon, size: 18, color: accentColor),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: scaledChatTextStyleOrNull(
                          textTheme.labelMedium?.copyWith(
                            color: accentColor,
                            fontWeight: FontWeight.w700,
                          ),
                          chatFontScale,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        message.previewText(context.l10n),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: scaledChatTextStyleOrNull(
                          textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                            height: 1.25,
                          ),
                          chatFontScale,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          // Over the text rather than beside it, which keeps the text as wide
          // as it was; nothing in there reacts to a press.
          PositionedDirectional(
            top: 0,
            bottom: 0,
            end: 0,
            child: MinTapTarget(
              alignment: AlignmentDirectional.centerEnd,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(
                  end: _cancelButtonEndInset,
                ),
                child: IconButton(
                  onPressed: onCancel,
                  icon: const Icon(Icons.close_rounded),
                  iconSize: 18,
                  tooltip: tooltip,
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    foregroundColor: colorScheme.onSurfaceVariant,
                    minimumSize: const Size(32, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// A quiet reminder of an uncommitted edit, shown instead of taking over the
/// composer while the user is writing another message.
class _PendingEditBanner extends StatelessWidget {
  final VoidCallback onPressed;

  const _PendingEditBanner({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;

    // The gap below the banner counts towards its touch area, so that the
    // composer moves as little as it can.
    return MinTapTarget(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Material(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: Semantics(
            button: true,
            child: InkWell(
              onTap: onPressed,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 7,
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.edit_note_rounded,
                      size: 18,
                      color: colorScheme.tertiary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: l10n.composePendingEdit),
                            const TextSpan(text: ' · '),
                            TextSpan(
                              text: l10n.composeContinueEdit,
                              style: TextStyle(
                                color: colorScheme.tertiary,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Why the attachments just picked, dropped or pasted did not open in the
/// preview, kept beside the composer until retried or dismissed.
class _AttachmentFailureBanner extends StatelessWidget {
  final AttachmentFailure failure;
  final VoidCallback onDismiss;

  const _AttachmentFailureBanner({
    required this.failure,
    required this.onDismiss,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Material(
      color: colorScheme.errorContainer,
      borderRadius: BorderRadius.circular(14),
      child: Padding(
        padding: const EdgeInsetsDirectional.only(start: 12, end: 4),
        child: Row(
          children: [
            Icon(
              Icons.error_outline_rounded,
              size: 18,
              color: colorScheme.onErrorContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                failure.message(l10n),
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: colorScheme.onErrorContainer),
              ),
            ),
            TextButton(
              onPressed: failure.retry,
              style: TextButton.styleFrom(
                foregroundColor: colorScheme.onErrorContainer,
              ),
              child: Text(l10n.retry),
            ),
            IconButton(
              tooltip: l10n.close,
              onPressed: onDismiss,
              color: colorScheme.onErrorContainer,
              iconSize: 18,
              icon: const Icon(Icons.close),
            ),
          ],
        ),
      ),
    );
  }
}

/// Opens what can be attached: photos and videos from the system picker,
/// the system camera on phones, any file, or a new poll.
class _AttachmentButton extends StatelessWidget {
  final bool isPreparingAttachments;
  final bool isEditing;
  final bool hasVoiceRecordingState;
  final Future<void> Function() onPickMedia;
  final Future<void> Function() onCaptureMedia;
  final Future<void> Function() onTakePhoto;
  final Future<void> Function() onRecordVideo;
  final Future<void> Function() onPickFile;
  final Future<void> Function() onCreatePoll;

  const _AttachmentButton({
    required this.isPreparingAttachments,
    required this.isEditing,
    required this.hasVoiceRecordingState,
    required this.onPickMedia,
    required this.onCaptureMedia,
    required this.onTakePhoto,
    required this.onRecordVideo,
    required this.onPickFile,
    required this.onCreatePoll,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      tooltip: context.l10n.composeAttach,
      onPressed: isPreparingAttachments || isEditing || hasVoiceRecordingState
          ? null
          : () => _showAttachmentMenu(context),
      icon: isPreparingAttachments
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.add),
      visualDensity: VisualDensity.compact,
    );
  }

  Future<void> _showAttachmentMenu(BuildContext context) async {
    final renderBox = context.findRenderObject() as RenderBox;
    final offset = renderBox.localToGlobal(Offset.zero);
    final l10n = context.l10n;
    final camera = mediaCameraOf(defaultTargetPlatform);

    final action = await showPopDialogMenu<_AttachmentAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy - 8,
        offset.dx + renderBox.size.width,
        offset.dy,
      ),
      opensAbove: true,
      anchor: context,
      items: popDialogMenuGroups([
        [
          PopDialogMenuItem(
            value: _AttachmentAction.media,
            icon: Icons.photo_library_outlined,
            label: l10n.composeAttachMedia,
          ),
          if (camera == MediaCamera.photoOrVideo)
            PopDialogMenuItem(
              value: _AttachmentAction.camera,
              icon: Icons.photo_camera_outlined,
              label: l10n.composeAttachCamera,
            ),
          if (camera == MediaCamera.photoAndVideoApart) ...[
            PopDialogMenuItem(
              value: _AttachmentAction.takePhoto,
              icon: Icons.photo_camera_outlined,
              label: l10n.composeAttachTakePhoto,
            ),
            PopDialogMenuItem(
              value: _AttachmentAction.recordVideo,
              icon: Icons.videocam_outlined,
              label: l10n.composeAttachRecordVideo,
            ),
          ],
        ],
        [
          PopDialogMenuItem(
            value: _AttachmentAction.file,
            icon: Icons.insert_drive_file_outlined,
            label: l10n.composeAttachFile,
          ),
          PopDialogMenuItem(
            value: _AttachmentAction.poll,
            icon: Icons.poll_outlined,
            label: l10n.composeAttachPoll,
          ),
        ],
      ]),
    );
    switch (action) {
      case _AttachmentAction.media:
        await onPickMedia();
      case _AttachmentAction.camera:
        await onCaptureMedia();
      case _AttachmentAction.takePhoto:
        await onTakePhoto();
      case _AttachmentAction.recordVideo:
        await onRecordVideo();
      case _AttachmentAction.file:
        await onPickFile();
      case _AttachmentAction.poll:
        await onCreatePoll();
      case null:
        break;
    }
  }
}

class _ComposeInputField extends StatelessWidget {
  final FormattingTextEditingController textController;
  final FocusNode focusNode;
  final UndoHistoryController undoController;
  final VoiceComposer voice;
  final bool isEditing;
  final bool isEditingAttachment;
  final String hintText;
  final double chatFontScale;
  final ValueChanged<FormatAction> onFormatAction;
  final VoidCallback onSend;
  final Future<bool> Function()? onPasteAttachments;

  /// Takes images a keyboard inserts, e.g. from its clipboard.
  final ValueChanged<KeyboardInsertedContent>? onInsertContent;
  final VoidCallback onOpenImagePacks;

  const _ComposeInputField({
    required this.textController,
    required this.focusNode,
    required this.undoController,
    required this.voice,
    required this.isEditing,
    required this.isEditingAttachment,
    required this.hintText,
    required this.chatFontScale,
    required this.onFormatAction,
    required this.onSend,
    required this.onPasteAttachments,
    required this.onInsertContent,
    required this.onOpenImagePacks,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    final pendingRecording = voice.pending;
    final isTyping = !voice.isBusy;
    final l10n = context.l10n;

    return _VoiceRecordingKeys(
      isActive: voice.isLocked || pendingRecording != null,
      onCancel: voice.isLocked
          ? () => unawaited(voice.onFinish(discard: true))
          : voice.onClearPending,
      onSend: onSend,
      child: Container(
        constraints: const BoxConstraints(minHeight: 48),
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(28),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            if (voice.isLocked)
              IconButton(
                tooltip: l10n.voiceRecordCancel,
                onPressed: () => unawaited(voice.onFinish(discard: true)),
                icon: const Icon(Icons.delete_outline_rounded),
                color: colorScheme.onSurfaceVariant,
              ),
            Expanded(
              // The other children of the row come and go around it.
              key: const ValueKey('composerContent'),
              child: MotionSwitcher(
                duration: Motion.of(context).short4,
                enterCurve: Motion.enter,
                exitCurve: Motion.exit,
                child: voice.isRecording
                    ? _RecordingVoicePanel(
                        key: ValueKey(('recording', voice.contentSwap)),
                        voice: voice,
                        chatFontScale: chatFontScale,
                      )
                    : pendingRecording != null
                    ? _PendingVoiceRecordingPlayer(
                        key: ValueKey(('pending', voice.contentSwap)),
                        recording: pendingRecording,
                        onClear: voice.onClearPending,
                      )
                    : _MessageTextField(
                        key: ValueKey(('text', voice.contentSwap)),
                        textController: textController,
                        focusNode: focusNode,
                        undoController: undoController,
                        isEditing: isEditing,
                        hintText: hintText,
                        chatFontScale: chatFontScale,
                        onFormatAction: onFormatAction,
                        onPasteAttachments: isEditing
                            ? null
                            : onPasteAttachments,
                        onInsertContent: isEditing ? null : onInsertContent,
                      ),
              ),
            ),
            if (isTyping)
              IconButton(
                tooltip: context.l10n.composeStickersAndEmoji,
                onPressed: onOpenImagePacks,
                icon: const Icon(Icons.emoji_emotions_outlined),
                color: colorScheme.onSurfaceVariant,
              ),
            if (voice.isLocked)
              IconButton(
                tooltip: l10n.voiceRecordPause,
                onPressed: () => unawaited(voice.onFinish()),
                icon: const Icon(Icons.pause_rounded),
                color: colorScheme.onSurfaceVariant,
              ),
            if (pendingRecording != null)
              IconButton(
                tooltip: l10n.voiceRecordResume,
                onPressed: voice.onResume,
                icon: const Icon(Icons.mic_none_rounded),
                color: colorScheme.onSurfaceVariant,
              ),
            _ComposeActionButton(
              isEditing: isEditing,
              isEditingAttachment: isEditingAttachment,
              voice: voice,
              textController: textController,
              onSend: onSend,
            ),
          ],
        ),
      ),
    );
  }
}

class _MessageTextField extends StatelessWidget {
  final FormattingTextEditingController textController;
  final FocusNode focusNode;
  final UndoHistoryController undoController;
  final bool isEditing;
  final String hintText;
  final double chatFontScale;
  final ValueChanged<FormatAction> onFormatAction;
  final Future<bool> Function()? onPasteAttachments;

  /// Takes images a keyboard inserts, e.g. from its clipboard.
  final ValueChanged<KeyboardInsertedContent>? onInsertContent;

  const _MessageTextField({
    super.key,
    required this.textController,
    required this.focusNode,
    required this.undoController,
    required this.isEditing,
    required this.hintText,
    required this.chatFontScale,
    required this.onFormatAction,
    required this.onPasteAttachments,
    required this.onInsertContent,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return AttachmentPasteActions(
      onPasteAttachments: onPasteAttachments,
      child: FormattingCodeBackdrop(
        controller: textController,
        child: TextField(
          controller: textController,
          focusNode: focusNode,
          undoController: undoController,
          minLines: 1,
          maxLines: 3,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          contextMenuBuilder: (context, editableTextState) =>
              FormattingContextMenu(
                editableTextState: editableTextState,
                onAction: onFormatAction,
                onPasteAttachments: onPasteAttachments,
              ),
          contentInsertionConfiguration: switch (onInsertContent) {
            final onInsertContent? => ContentInsertionConfiguration(
              onContentInserted: onInsertContent,
              allowedMimeTypes: pastedImageMimeTypes,
            ),
            null => null,
          },
          decoration: InputDecoration(
            hintText: isEditing
                ? context.l10n.composeEditMessageHint
                : hintText,
            border: InputBorder.none,
            isCollapsed: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 14,
            ),
            hintStyle: scaledChatTextStyle(
              TextStyle(color: colorScheme.onSurfaceVariant),
              chatFontScale,
            ),
          ),
          style: scaledChatTextStyleOrNull(
            Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.3),
            chatFontScale,
          ),
        ),
      ),
    );
  }
}

class _PendingVoiceRecordingPlayer extends StatefulWidget {
  final PendingVoiceRecording recording;
  final VoidCallback onClear;

  const _PendingVoiceRecordingPlayer({
    super.key,
    required this.recording,
    required this.onClear,
  });

  @override
  State<_PendingVoiceRecordingPlayer> createState() =>
      _PendingVoiceRecordingPlayerState();
}

class _PendingVoiceRecordingPlayerState
    extends State<_PendingVoiceRecordingPlayer> {
  static MessageAudioPlaybackController get _playback =>
      MessageAudioPlaybackController.instance;

  String get _playbackKey => pendingVoicePlaybackKey(widget.recording.path);

  Future<void> _togglePlayback() {
    return _playback.playFile(
      key: _playbackKey,
      path: widget.recording.path,
      fallbackDuration: widget.recording.duration,
    );
  }

  void _seek(Duration position) {
    _playback.seek(_playbackKey, position);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final foreground = colorScheme.primary;
    final subtleForeground = colorScheme.onSurfaceVariant;

    return ValueListenableBuilder<AudioPlaybackSnapshot>(
      valueListenable: _playback.snapshot,
      builder: (context, snapshot, _) {
        final isActive = snapshot.activeKey == _playbackKey;
        final position = isActive ? snapshot.position : Duration.zero;
        final duration = isActive
            ? snapshot.duration ?? widget.recording.duration
            : widget.recording.duration;
        final bufferedPosition = isActive
            ? snapshot.bufferedPosition
            : widget.recording.duration;
        final state = _PendingVoicePlaybackState(
          isActive: isActive,
          isPlaying: isActive && snapshot.playing,
          isLoading: isActive && snapshot.isLoading,
          hasError: isActive && snapshot.error != null,
          position: position,
          bufferedPosition: bufferedPosition,
          duration: duration,
        );

        return _PendingVoiceRecordingControls(
          state: state,
          foreground: foreground,
          subtleForeground: subtleForeground,
          buttonBackground: colorScheme.primaryContainer,
          buttonForeground: colorScheme.onPrimaryContainer,
          clearButtonForeground: colorScheme.onSurfaceVariant,
          onTogglePlayback: _togglePlayback,
          onSeek: _seek,
          onClear: widget.onClear,
        );
      },
    );
  }
}

class _PendingVoicePlaybackState {
  final bool isActive;
  final bool isPlaying;
  final bool isLoading;
  final bool hasError;
  final Duration position;
  final Duration bufferedPosition;
  final Duration? duration;

  const _PendingVoicePlaybackState({
    required this.isActive,
    required this.isPlaying,
    required this.isLoading,
    required this.hasError,
    required this.position,
    required this.bufferedPosition,
    required this.duration,
  });
}

class _PendingVoiceRecordingControls extends StatelessWidget {
  final _PendingVoicePlaybackState state;
  final Color foreground;
  final Color subtleForeground;
  final Color buttonBackground;
  final Color buttonForeground;
  final Color clearButtonForeground;
  final VoidCallback onTogglePlayback;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onClear;

  const _PendingVoiceRecordingControls({
    required this.state,
    required this.foreground,
    required this.subtleForeground,
    required this.buttonBackground,
    required this.buttonForeground,
    required this.clearButtonForeground,
    required this.onTogglePlayback,
    required this.onSeek,
    required this.onClear,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 48,
      child: Padding(
        padding: const EdgeInsets.only(left: 1),
        child: Row(
          children: [
            Expanded(
              child: _PendingVoiceTimeline(
                state: state,
                foreground: foreground,
                subtleForeground: subtleForeground,
                buttonBackground: buttonBackground,
                buttonForeground: buttonForeground,
                onTogglePlayback: onTogglePlayback,
                onSeek: onSeek,
              ),
            ),
            MinTapTarget(
              alignment: AlignmentDirectional.centerEnd,
              child: IconButton(
                onPressed: onClear,
                icon: const Icon(Icons.close_rounded),
                tooltip: context.l10n.composeClearRecording,
                visualDensity: VisualDensity.compact,
                style: IconButton.styleFrom(
                  foregroundColor: clearButtonForeground,
                  minimumSize: const Size(36, 36),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PendingVoiceTimeline extends StatelessWidget {
  final _PendingVoicePlaybackState state;
  final Color foreground;
  final Color subtleForeground;
  final Color buttonBackground;
  final Color buttonForeground;
  final VoidCallback onTogglePlayback;
  final ValueChanged<Duration> onSeek;

  const _PendingVoiceTimeline({
    required this.state,
    required this.foreground,
    required this.subtleForeground,
    required this.buttonBackground,
    required this.buttonForeground,
    required this.onTogglePlayback,
    required this.onSeek,
  });

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(minWidth: 180, maxWidth: 320),
      child: Row(
        children: [
          MinTapTarget(
            child: AudioPlayButton(
              size: 38,
              background: buttonBackground,
              foreground: buttonForeground,
              isPlaying: state.isPlaying,
              isLoading: state.isLoading,
              errorMessage: state.hasError
                  ? context.l10n.composeUnableToPlay
                  : null,
              onToggle: onTogglePlayback,
            ),
          ),
          const SizedBox(width: 5),
          Expanded(
            child: _PendingVoiceProgress(
              state: state,
              foreground: foreground,
              subtleForeground: subtleForeground,
              onSeek: onSeek,
            ),
          ),
        ],
      ),
    );
  }
}

class _PendingVoiceProgress extends StatelessWidget {
  final _PendingVoicePlaybackState state;
  final Color foreground;
  final Color subtleForeground;
  final ValueChanged<Duration> onSeek;

  const _PendingVoiceProgress({
    required this.state,
    required this.foreground,
    required this.subtleForeground,
    required this.onSeek,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AudioProgressSlider(
          position: state.position,
          bufferedPosition: state.bufferedPosition,
          duration: state.duration,
          waveformSamples: const [],
          activeColor: foreground,
          bufferedColor: foreground.withValues(alpha: 0.32),
          inactiveColor: foreground.withValues(alpha: 0.18),
          onSeek: state.hasError ? null : onSeek,
          height: 20,
        ),
        const SizedBox(height: 1),
        _PendingVoiceStatus(state: state, subtleForeground: subtleForeground),
      ],
    );
  }
}

class _PendingVoiceStatus extends StatelessWidget {
  final _PendingVoicePlaybackState state;
  final Color subtleForeground;

  const _PendingVoiceStatus({
    required this.state,
    required this.subtleForeground,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(Icons.mic_none_rounded, size: 14, color: subtleForeground),
        const SizedBox(width: 4),
        Flexible(
          child: Text(
            state.hasError
                ? context.l10n.composeUnableToPlay
                : formatAudioTime(state.position, state.duration),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: subtleForeground,
              fontWeight: FontWeight.w600,
              height: 1,
            ),
          ),
        ),
      ],
    );
  }
}

class _ComposeActionButton extends StatelessWidget {
  final bool isEditing;

  /// An attachment's caption may be edited down to nothing.
  final bool isEditingAttachment;
  final VoiceComposer voice;
  final TextEditingController textController;
  final VoidCallback onSend;

  const _ComposeActionButton({
    required this.isEditing,
    required this.isEditingAttachment,
    required this.voice,
    required this.textController,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: textController,
      builder: (context, value, _) {
        final hasText = value.text.trim().isNotEmpty;
        final canSend =
            hasText ||
            voice.pending != null ||
            voice.isLocked ||
            isEditingAttachment;
        final isHolding = voice.stage == VoiceRecordingStage.holding;
        // A press that holds a recording keeps its button whatever the text
        // does meanwhile.
        final showsSend = !isHolding && (canSend || isEditing);
        return MotionSwitcher(
          duration: Motion.of(context).short3,
          hiddenScale: _hiddenScale,
          child: showsSend
              ? _SendMessageButton(
                  key: const ValueKey(_ComposeAction.send),
                  canSend: canSend,
                  isEditing: isEditing,
                  onSend: onSend,
                )
              : _VoiceRecordButton(
                  key: const ValueKey(_ComposeAction.record),
                  isHolding: isHolding,
                  slide: voice.slide,
                  onStart: voice.onStart,
                  onFinish: voice.onFinish,
                  onLock: voice.onLock,
                ),
        );
      },
    );
  }

  /// How large the send and the record button are, relative to their size,
  /// while one gives way to the other.
  static const double _hiddenScale = 0.7;
}

enum _ComposeAction { send, record }

class _SendMessageButton extends StatelessWidget {
  final bool canSend;
  final bool isEditing;
  final VoidCallback onSend;

  const _SendMessageButton({
    super.key,
    required this.canSend,
    required this.isEditing,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    // Whether it can send shows in its fill, which fades between the two.
    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: MotionSwitcher(
        duration: Motion.of(context).short3,
        child: IconButton(
          key: ValueKey((canSend, isEditing)),
          onPressed: canSend ? onSend : null,
          icon: Icon(
            isEditing ? Icons.check_rounded : Icons.arrow_upward_rounded,
          ),
          tooltip: isEditing
              ? context.l10n.composeSaveEdit
              : context.l10n.composeSendMessage,
          style: IconButton.styleFrom(
            backgroundColor: canSend ? colorScheme.primary : Colors.transparent,
            foregroundColor: canSend
                ? colorScheme.onPrimary
                : colorScheme.onSurfaceVariant,
            disabledForegroundColor: colorScheme.onSurfaceVariant,
            minimumSize: const Size(40, 40),
          ),
        ),
      ),
    );
  }
}

enum _AttachmentAction { media, camera, takePhoto, recordVideo, file, poll }

/// Where the suggestions for what is typed at the cursor appear: they rise
/// into place as they fade in, and the room they take follows them in the
/// shortest step as typing narrows them down, so that it keeps up with every
/// key.
class _ComposerSuggestions extends StatelessWidget {
  /// How far below its place the list starts to rise.
  static const double rise = 8;

  final Widget? suggestions;

  const _ComposerSuggestions({required this.suggestions});

  @override
  Widget build(BuildContext context) {
    final motion = Motion.of(context);
    final suggestions = this.suggestions;
    return MotionAnimatedSize(
      duration: motion.short2,
      alignment: Alignment.bottomCenter,
      child: SizedBox(
        width: double.infinity,
        child: MotionPresence(
          enter: motion.short3,
          exit: motion.short2,
          hiddenScale: 1,
          hiddenOffset: const Offset(0, rise),
          child: suggestions == null
              ? null
              : Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: suggestions,
                ),
        ),
      ),
    );
  }
}

/// The suggestions of a [ComposerCompletion] for what is being typed at the
/// cursor, such as the room members of an @mention, the emoji of a
/// `:shortcode` or the slash commands. The highlighted one is what Enter or
/// Tab picks; it is only marked while the keyboard is in use, so touch input
/// looks as it always did.
///
/// It shows what the completion held when it was made rather than what the
/// completion holds by now, so that a list on its way out keeps showing what
/// it showed.
class _ComposerSuggestionList<S> extends StatefulWidget {
  final List<S> suggestions;
  final int highlightedIndex;
  final Widget Function(BuildContext context, S suggestion, bool isHighlighted)
  itemBuilder;

  const _ComposerSuggestionList({
    required this.suggestions,
    required this.highlightedIndex,
    required this.itemBuilder,
  });

  @override
  State<_ComposerSuggestionList<S>> createState() =>
      _ComposerSuggestionListState<S>();
}

class _ComposerSuggestionListState<S>
    extends State<_ComposerSuggestionList<S>> {
  final GlobalKey _highlightedItemKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addHighlightModeListener(_onHighlightModeChanged);
  }

  @override
  void didUpdateWidget(_ComposerSuggestionList<S> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = oldWidget.highlightedIndex;
    final current = widget.highlightedIndex;
    if (current != previous) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _revealHighlightedItem(movedDown: current > previous),
      );
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeHighlightModeListener(_onHighlightModeChanged);
    super.dispose();
  }

  void _onHighlightModeChanged(FocusHighlightMode mode) => setState(() {});

  void _revealHighlightedItem({required bool movedDown}) {
    final itemContext = _highlightedItemKey.currentContext;
    if (itemContext == null) {
      return;
    }
    Scrollable.ensureVisible(
      itemContext,
      alignmentPolicy: movedDown
          ? ScrollPositionAlignmentPolicy.keepVisibleAtEnd
          : ScrollPositionAlignmentPolicy.keepVisibleAtStart,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final showsHighlight =
        FocusManager.instance.highlightMode == FocusHighlightMode.traditional;
    final suggestions = widget.suggestions;
    final highlightedIndex = widget.highlightedIndex;
    return Semantics(
      container: true,
      liveRegion: true,
      label: context.l10n.composeSuggestionCount(suggestions.length),
      child: Container(
        constraints: const BoxConstraints(maxHeight: 240),
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(12),
        ),
        child: ListView.builder(
          shrinkWrap: true,
          padding: EdgeInsets.zero,
          itemCount: suggestions.length,
          itemBuilder: (context, index) {
            final isHighlighted = index == highlightedIndex;
            return KeyedSubtree(
              key: isHighlighted ? _highlightedItemKey : null,
              child: widget.itemBuilder(
                context,
                suggestions[index],
                isHighlighted && showsHighlight,
              ),
            );
          },
        ),
      ),
    );
  }
}

/// A row of [_ComposerSuggestionList].
class _ComposerSuggestionItem extends StatelessWidget {
  final Widget leading;
  final String title;
  final String subtitle;
  final bool isHighlighted;
  final VoidCallback onTap;

  /// Read instead of [title] and [subtitle], when those don't say enough.
  final String? semanticLabel;

  const _ComposerSuggestionItem({
    required this.leading,
    required this.title,
    required this.subtitle,
    required this.isHighlighted,
    required this.onTap,
    this.semanticLabel,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return MergeSemantics(
      child: Semantics(
        button: true,
        onTap: onTap,
        selected: isHighlighted,
        label: semanticLabel,
        excludeSemantics: semanticLabel != null,
        child: Material(
          type: isHighlighted ? MaterialType.canvas : MaterialType.transparency,
          color: isHighlighted ? colorScheme.secondaryContainer : null,
          child: InkWell(
            // The composer keeps focus; the keyboard reaches the items
            // through it, not through focus traversal.
            canRequestFocus: false,
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  ExcludeSemantics(child: leading),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodyMedium?.copyWith(
                            color: isHighlighted
                                ? colorScheme.onSecondaryContainer
                                : null,
                          ),
                        ),
                        Text(
                          subtitle,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: textTheme.bodySmall?.copyWith(
                            color: isHighlighted
                                ? colorScheme.onSecondaryContainer
                                : colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _MentionSuggestionItem extends StatelessWidget {
  final RoomMember member;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _MentionSuggestionItem({
    required this.member,
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final displayName = member.displayName.isNotEmpty
        ? member.displayName
        : member.userId;
    return _ComposerSuggestionItem(
      leading: Avatar(
        name: displayName,
        avatarUrl: member.avatarUrl,
        radius: 16,
      ),
      title: displayName,
      subtitle: member.userId,
      isHighlighted: isHighlighted,
      onTap: onTap,
    );
  }
}

/// `@room`, which notifies everyone in the room.
class _RoomMentionSuggestionItem extends StatelessWidget {
  final bool isHighlighted;
  final VoidCallback onTap;

  const _RoomMentionSuggestionItem({
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return _ComposerSuggestionItem(
      leading: CircleAvatar(
        radius: 16,
        backgroundColor: colorScheme.tertiaryContainer,
        foregroundColor: colorScheme.onTertiaryContainer,
        child: const Icon(Icons.campaign_outlined, size: 18),
      ),
      title: '@$roomMentionKeyword',
      subtitle: context.l10n.chatRoomMentionRoomDescription,
      isHighlighted: isHighlighted,
      onTap: onTap,
    );
  }
}

/// A standard emoji in the default skin tone with its name, or an emoticon
/// with the name of its pack.
class _EmojiSuggestionItem extends StatelessWidget {
  static const double _leadingSize = 32;

  final EmojiSuggestion suggestion;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _EmojiSuggestionItem({
    required this.suggestion,
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final (leading, subtitle) = switch (suggestion) {
      StandardEmojiSuggestion(:final entry) => (
        EmojiGlyph(
          entry.withSkinTone(AppSettingsScope.of(context).emojiSkinTone),
          size: 22,
        ),
        EmojiCatalog.annotation(
              entry.emoji,
              chinese: Localizations.localeOf(context).languageCode == 'zh',
            )?.name ??
            '',
      ),
      CustomEmojiSuggestion(:final image, :final packName) => (
        MxcImage(
          url: image.url,
          width: _leadingSize,
          height: _leadingSize,
          semanticLabel: image.label,
        ),
        packName,
      ),
    };
    return _ComposerSuggestionItem(
      leading: SizedBox.square(
        dimension: _leadingSize,
        child: Center(child: leading),
      ),
      title: ':${suggestion.shortcode}:',
      subtitle: subtitle,
      isHighlighted: isHighlighted,
      onTap: onTap,
    );
  }
}

/// A slash command with what it does.
class _CommandSuggestionItem extends StatelessWidget {
  final SlashCommand command;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _CommandSuggestionItem({
    required this.command,
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (icon, description) = switch (command) {
      SlashCommand.me => (Icons.directions_run, l10n.composeCommandMe),
      SlashCommand.shrug => (
        Icons.sentiment_neutral_outlined,
        l10n.composeCommandShrug,
      ),
      SlashCommand.spoiler => (
        Icons.visibility_off_outlined,
        l10n.composeCommandSpoiler,
      ),
      SlashCommand.md => (Icons.code, l10n.composeCommandMarkdown),
      SlashCommand.plain => (Icons.notes, l10n.composeCommandPlain),
    };
    return _ComposerSuggestionItem(
      leading: SizedBox.square(
        dimension: 32,
        child: Icon(
          icon,
          size: 20,
          color: isHighlighted
              ? Theme.of(context).colorScheme.onSecondaryContainer
              : Theme.of(context).colorScheme.onSurfaceVariant,
        ),
      ),
      title: command.trigger,
      subtitle: description,
      semanticLabel: l10n.composeCommandSemanticLabel(
        command.trigger,
        description,
      ),
      isHighlighted: isHighlighted,
      onTap: onTap,
    );
  }
}
