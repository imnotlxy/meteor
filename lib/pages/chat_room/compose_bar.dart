part of 'chat_room_page.dart';

class _ComposeBar extends StatelessWidget {
  final FormattingTextEditingController textController;
  final FocusNode focusNode;
  final UndoHistoryController undoController;
  final bool isPreparingAttachments;
  final _AttachmentFailure? attachmentFailure;
  final VoidCallback onDismissAttachmentFailure;
  final String? sendFailure;
  final bool isRecordingVoice;
  final _PendingVoiceRecording? pendingVoiceRecording;
  final ChatMessage? replyingToMessage;
  final ChatMessage? editingMessage;
  final String hintText;
  final double chatFontScale;
  final ComposerCompletion<Object, RoomMember> mentions;
  final ValueChanged<RoomMember> onSelectMention;
  final ComposerCompletion<Object, EmojiSuggestion> emoji;
  final ValueChanged<EmojiSuggestion> onSelectEmoji;
  final ComposerCompletion<Object, SlashCommand> commands;
  final ValueChanged<SlashCommand> onSelectCommand;
  final ValueChanged<FormatAction> onFormatAction;
  final VoidCallback onSend;
  final Future<void> Function() onPickMedia;
  final Future<void> Function() onCaptureMedia;
  final Future<void> Function() onTakePhoto;
  final Future<void> Function() onRecordVideo;
  final Future<void> Function() onPickFile;
  final Future<bool> Function()? onPasteAttachments;
  final Future<void> Function() onStartVoiceRecording;
  final Future<void> Function({bool discard}) onFinishVoiceRecording;
  final VoidCallback onClearPendingVoiceRecording;
  final Future<void> Function() onCreatePoll;
  final VoidCallback onOpenImagePacks;
  final VoidCallback onCancelReply;
  final VoidCallback onCancelEdit;

  /// Set while an edit whose send failed waits in the edit slot.
  final VoidCallback? onResumePendingEdit;

  const _ComposeBar({
    required this.textController,
    required this.focusNode,
    required this.undoController,
    required this.isPreparingAttachments,
    required this.attachmentFailure,
    required this.onDismissAttachmentFailure,
    required this.sendFailure,
    required this.isRecordingVoice,
    required this.pendingVoiceRecording,
    required this.replyingToMessage,
    required this.editingMessage,
    required this.hintText,
    required this.chatFontScale,
    required this.mentions,
    required this.onSelectMention,
    required this.emoji,
    required this.onSelectEmoji,
    required this.commands,
    required this.onSelectCommand,
    required this.onFormatAction,
    required this.onSend,
    required this.onPickMedia,
    required this.onCaptureMedia,
    required this.onTakePhoto,
    required this.onRecordVideo,
    required this.onPickFile,
    required this.onPasteAttachments,
    required this.onStartVoiceRecording,
    required this.onFinishVoiceRecording,
    required this.onClearPendingVoiceRecording,
    required this.onCreatePoll,
    required this.onOpenImagePacks,
    required this.onCancelReply,
    required this.onCancelEdit,
    this.onResumePendingEdit,
  });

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
              if (commands.isShown) ...[
                _ComposerSuggestionList(
                  completion: commands,
                  itemBuilder: (context, command, isHighlighted) =>
                      _CommandSuggestionItem(
                        command: command,
                        isHighlighted: isHighlighted,
                        onTap: () => onSelectCommand(command),
                      ),
                ),
                const SizedBox(height: 8),
              ] else if (emoji.isShown) ...[
                _ComposerSuggestionList(
                  completion: emoji,
                  itemBuilder: (context, suggestion, isHighlighted) =>
                      _EmojiSuggestionItem(
                        suggestion: suggestion,
                        isHighlighted: isHighlighted,
                        onTap: () => onSelectEmoji(suggestion),
                      ),
                ),
                const SizedBox(height: 8),
              ] else if (mentions.isShown) ...[
                _ComposerSuggestionList(
                  completion: mentions,
                  itemBuilder: (context, member, isHighlighted) =>
                      _MentionSuggestionItem(
                        member: member,
                        isHighlighted: isHighlighted,
                        onTap: () => onSelectMention(member),
                      ),
                ),
                const SizedBox(height: 8),
              ],
              if (attachmentFailure case final failure?) ...[
                _AttachmentFailureBanner(
                  failure: failure,
                  onDismiss: onDismissAttachmentFailure,
                ),
                const SizedBox(height: 8),
              ],
              if (sendFailure case final failure?) ...[
                Semantics(liveRegion: true, child: InlineError(failure)),
                const SizedBox(height: 8),
              ],
              if (onResumePendingEdit case final onResume?
                  when editingMessage == null) ...[
                _PendingEditBanner(onPressed: onResume),
                const SizedBox(height: 8),
              ],
              if (editingMessage != null) ...[
                _ComposeModePreview(
                  message: editingMessage!,
                  mode: _ComposeMode.edit,
                  chatFontScale: chatFontScale,
                  onCancel: onCancelEdit,
                ),
                const SizedBox(height: 8),
              ] else if (replyingToMessage != null) ...[
                _ComposeModePreview(
                  message: replyingToMessage!,
                  mode: _ComposeMode.reply,
                  chatFontScale: chatFontScale,
                  onCancel: onCancelReply,
                ),
                const SizedBox(height: 8),
              ],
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
                    hasVoiceRecordingState:
                        isRecordingVoice || pendingVoiceRecording != null,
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
                      isRecordingVoice: isRecordingVoice,
                      pendingVoiceRecording: pendingVoiceRecording,
                      isEditing: editingMessage != null,
                      isEditingAttachment:
                          editingMessage?.hasAttachment ?? false,
                      hintText: hintText,
                      chatFontScale: chatFontScale,
                      onFormatAction: onFormatAction,
                      onSend: onSend,
                      onPasteAttachments: onPasteAttachments,
                      onStartVoiceRecording: onStartVoiceRecording,
                      onFinishVoiceRecording: onFinishVoiceRecording,
                      onClearPendingVoiceRecording:
                          onClearPendingVoiceRecording,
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
    final isDesktop = switch (Theme.of(context).platform) {
      TargetPlatform.linux ||
      TargetPlatform.macOS ||
      TargetPlatform.windows => true,
      TargetPlatform.android ||
      TargetPlatform.fuchsia ||
      TargetPlatform.iOS => false,
    };
    if (!isDesktop) {
      return const SizedBox.shrink();
    }

    return ListenableBuilder(
      listenable: Listenable.merge([textController, focusNode]),
      builder: (context, _) {
        final isVisible =
            focusNode.hasFocus && textController.hasFormattableSelection;
        return AnimatedSize(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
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

class _ComposeModePreview extends StatelessWidget {
  final ChatMessage message;
  final _ComposeMode mode;
  final double chatFontScale;
  final VoidCallback onCancel;

  const _ComposeModePreview({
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
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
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
                  style: _scaledChatTextStyleOrNull(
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
                  style: _scaledChatTextStyleOrNull(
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
          IconButton(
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

    return Material(
      color: colorScheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(14),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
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
    );
  }
}

/// Why the attachments just picked, dropped or pasted did not open in the
/// preview, kept beside the composer until retried or dismissed.
class _AttachmentFailureBanner extends StatelessWidget {
  final _AttachmentFailure failure;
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
                failure.message,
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
  final bool isRecordingVoice;
  final _PendingVoiceRecording? pendingVoiceRecording;
  final bool isEditing;
  final bool isEditingAttachment;
  final String hintText;
  final double chatFontScale;
  final ValueChanged<FormatAction> onFormatAction;
  final VoidCallback onSend;
  final Future<bool> Function()? onPasteAttachments;
  final Future<void> Function() onStartVoiceRecording;
  final Future<void> Function({bool discard}) onFinishVoiceRecording;
  final VoidCallback onClearPendingVoiceRecording;
  final VoidCallback onOpenImagePacks;

  const _ComposeInputField({
    required this.textController,
    required this.focusNode,
    required this.undoController,
    required this.isRecordingVoice,
    required this.pendingVoiceRecording,
    required this.isEditing,
    required this.isEditingAttachment,
    required this.hintText,
    required this.chatFontScale,
    required this.onFormatAction,
    required this.onSend,
    required this.onPasteAttachments,
    required this.onStartVoiceRecording,
    required this.onFinishVoiceRecording,
    required this.onClearPendingVoiceRecording,
    required this.onOpenImagePacks,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    final pendingRecording = pendingVoiceRecording;
    final isTyping = !isRecordingVoice && pendingRecording == null;

    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(28),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              switchInCurve: Curves.easeOutCubic,
              switchOutCurve: Curves.easeOutCubic,
              child: isRecordingVoice
                  ? _RecordingVoicePanel(
                      key: const ValueKey('recording'),
                      chatFontScale: chatFontScale,
                    )
                  : pendingRecording != null
                  ? _PendingVoiceRecordingPlayer(
                      key: ValueKey(pendingRecording.path),
                      recording: pendingRecording,
                      onClear: onClearPendingVoiceRecording,
                    )
                  : _MessageTextField(
                      key: const ValueKey('text'),
                      textController: textController,
                      focusNode: focusNode,
                      undoController: undoController,
                      isEditing: isEditing,
                      hintText: hintText,
                      chatFontScale: chatFontScale,
                      onFormatAction: onFormatAction,
                      onPasteAttachments: isEditing ? null : onPasteAttachments,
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
          _ComposeActionButton(
            isEditing: isEditing,
            isEditingAttachment: isEditingAttachment,
            isRecordingVoice: isRecordingVoice,
            hasPendingVoiceRecording: pendingRecording != null,
            textController: textController,
            onSend: onSend,
            onStartVoiceRecording: onStartVoiceRecording,
            onFinishVoiceRecording: onFinishVoiceRecording,
          ),
        ],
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
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return AttachmentPasteActions(
      onPasteAttachments: onPasteAttachments,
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
            ),
        decoration: InputDecoration(
          hintText: isEditing ? context.l10n.composeEditMessageHint : hintText,
          border: InputBorder.none,
          isCollapsed: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 14,
            vertical: 14,
          ),
          hintStyle: _scaledChatTextStyle(
            TextStyle(color: colorScheme.onSurfaceVariant),
            chatFontScale,
          ),
        ),
        style: _scaledChatTextStyleOrNull(
          Theme.of(context).textTheme.bodyLarge?.copyWith(height: 1.3),
          chatFontScale,
        ),
      ),
    );
  }
}

class _RecordingVoicePanel extends StatelessWidget {
  final double chatFontScale;

  const _RecordingVoicePanel({super.key, required this.chatFontScale});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      child: Row(
        children: [
          Icon(Icons.fiber_manual_record_rounded, color: colorScheme.error),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              context.l10n.composeRecording,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _scaledChatTextStyleOrNull(
                Theme.of(context).textTheme.bodyLarge?.copyWith(
                  color: colorScheme.onSurface,
                  fontWeight: FontWeight.w600,
                  height: 1.3,
                ),
                chatFontScale,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _PendingVoiceRecordingPlayer extends StatefulWidget {
  final _PendingVoiceRecording recording;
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
  static _MessageAudioPlaybackController get _playback =>
      _MessageAudioPlaybackController.instance;

  String get _playbackKey => 'pending-voice|${widget.recording.path}';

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

    return ValueListenableBuilder<_AudioPlaybackSnapshot>(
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
        padding: const EdgeInsets.fromLTRB(6, 5, 0, 5),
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
            IconButton(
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
          _PendingVoicePlayButton(
            state: state,
            foreground: buttonForeground,
            background: buttonBackground,
            onTogglePlayback: onTogglePlayback,
          ),
          const SizedBox(width: 10),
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

class _PendingVoicePlayButton extends StatelessWidget {
  final _PendingVoicePlaybackState state;
  final Color foreground;
  final Color background;
  final VoidCallback onTogglePlayback;

  const _PendingVoicePlayButton({
    required this.state,
    required this.foreground,
    required this.background,
    required this.onTogglePlayback,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      color: background,
      shape: const CircleBorder(),
      child: InkWell(
        customBorder: const CircleBorder(),
        onTap: state.hasError ? null : onTogglePlayback,
        child: SizedBox(
          width: 38,
          height: 38,
          child: state.isLoading
              ? Padding(
                  padding: const EdgeInsets.all(10),
                  child: CircularProgressIndicator(
                    strokeWidth: 2.2,
                    color: foreground,
                  ),
                )
              : Icon(_icon, color: foreground),
        ),
      ),
    );
  }

  IconData get _icon {
    if (state.hasError) {
      return Icons.error_outline_rounded;
    }
    return state.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded;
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
        _AudioProgressSlider(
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
                : _formatAudioTime(state.position, state.duration),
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
  final bool isRecordingVoice;
  final bool hasPendingVoiceRecording;
  final TextEditingController textController;
  final VoidCallback onSend;
  final Future<void> Function() onStartVoiceRecording;
  final Future<void> Function({bool discard}) onFinishVoiceRecording;

  const _ComposeActionButton({
    required this.isEditing,
    required this.isEditingAttachment,
    required this.isRecordingVoice,
    required this.hasPendingVoiceRecording,
    required this.textController,
    required this.onSend,
    required this.onStartVoiceRecording,
    required this.onFinishVoiceRecording,
  });

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: textController,
      builder: (context, value, _) {
        final hasText = value.text.trim().isNotEmpty;
        final canSend =
            hasText || hasPendingVoiceRecording || isEditingAttachment;
        if (canSend || isEditing) {
          return _SendMessageButton(
            canSend: canSend,
            isEditing: isEditing,
            onSend: onSend,
          );
        }

        return _VoiceRecordButton(
          isRecordingVoice: isRecordingVoice,
          onStartVoiceRecording: onStartVoiceRecording,
          onFinishVoiceRecording: onFinishVoiceRecording,
        );
      },
    );
  }
}

/// Records a voice message while pressed and held. Keyboard and assistive
/// technology users activate it instead to toggle recording on and off.
class _VoiceRecordButton extends StatefulWidget {
  final bool isRecordingVoice;
  final Future<void> Function() onStartVoiceRecording;
  final Future<void> Function({bool discard}) onFinishVoiceRecording;

  const _VoiceRecordButton({
    required this.isRecordingVoice,
    required this.onStartVoiceRecording,
    required this.onFinishVoiceRecording,
  });

  @override
  State<_VoiceRecordButton> createState() => _VoiceRecordButtonState();
}

class _VoiceRecordButtonState extends State<_VoiceRecordButton> {
  bool _showFocusHighlight = false;

  late final Map<Type, Action<Intent>> _activationActions = {
    ActivateIntent: CallbackAction<ActivateIntent>(
      onInvoke: (_) => _toggleRecording(),
    ),
    ButtonActivateIntent: CallbackAction<ButtonActivateIntent>(
      onInvoke: (_) => _toggleRecording(),
    ),
  };

  void _startRecording() {
    unawaited(HapticFeedback.mediumImpact());
    unawaited(widget.onStartVoiceRecording());
  }

  void _finishRecording() {
    unawaited(HapticFeedback.lightImpact());
    unawaited(widget.onFinishVoiceRecording());
  }

  void _discardRecording() {
    unawaited(HapticFeedback.selectionClick());
    unawaited(widget.onFinishVoiceRecording(discard: true));
  }

  void _toggleRecording() {
    if (widget.isRecordingVoice) {
      _finishRecording();
      return;
    }
    _startRecording();
  }

  void _onShowFocusHighlight(bool showFocusHighlight) {
    setState(() {
      _showFocusHighlight = showFocusHighlight;
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final isRecordingVoice = widget.isRecordingVoice;
    final l10n = context.l10n;

    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: Semantics(
        button: true,
        enabled: true,
        label: l10n.voiceRecordLabel,
        value: isRecordingVoice
            ? l10n.voiceRecordValueRecording
            : l10n.voiceRecordValueNotRecording,
        hint: isRecordingVoice
            ? l10n.voiceRecordHintStop
            : l10n.voiceRecordHintStart,
        onTap: _toggleRecording,
        child: FocusableActionDetector(
          actions: _activationActions,
          mouseCursor: SystemMouseCursors.click,
          onShowFocusHighlight: _onShowFocusHighlight,
          child: Tooltip(
            message: isRecordingVoice
                ? l10n.voiceRecordTooltipStop
                : l10n.voiceRecordTooltipHold,
            // Long-press tooltips would steal the press-and-hold gesture.
            triggerMode: TooltipTriggerMode.manual,
            excludeFromSemantics: true,
            child: GestureDetector(
              excludeFromSemantics: true,
              onTapDown: (_) => _startRecording(),
              onTapUp: (_) => _finishRecording(),
              onTapCancel: _discardRecording,
              child: ExcludeSemantics(
                child: IconButton(
                  onPressed: null,
                  icon: Icon(
                    isRecordingVoice
                        ? Icons.stop_rounded
                        : Icons.mic_none_rounded,
                  ),
                  style: IconButton.styleFrom(
                    backgroundColor: isRecordingVoice
                        ? colorScheme.errorContainer
                        : Colors.transparent,
                    disabledForegroundColor: isRecordingVoice
                        ? colorScheme.onErrorContainer
                        : colorScheme.onSurfaceVariant,
                    minimumSize: const Size(40, 40),
                    side: _showFocusHighlight
                        ? BorderSide(color: colorScheme.primary, width: 2)
                        : null,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

@visibleForTesting
Widget voiceRecordButtonForTesting({
  required bool isRecordingVoice,
  required Future<void> Function() onStartVoiceRecording,
  required Future<void> Function({bool discard}) onFinishVoiceRecording,
}) {
  return _VoiceRecordButton(
    isRecordingVoice: isRecordingVoice,
    onStartVoiceRecording: onStartVoiceRecording,
    onFinishVoiceRecording: onFinishVoiceRecording,
  );
}

class _SendMessageButton extends StatelessWidget {
  final bool canSend;
  final bool isEditing;
  final VoidCallback onSend;

  const _SendMessageButton({
    required this.canSend,
    required this.isEditing,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: IconButton(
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
    );
  }
}

enum _AttachmentAction { media, camera, takePhoto, recordVideo, file, poll }

/// The suggestions of a [ComposerCompletion] for what is being typed at the
/// cursor, such as the room members of an @mention, the emoji of a
/// `:shortcode` or the slash commands. The highlighted one is what Enter or
/// Tab picks; it is only marked while the keyboard is in use, so touch input
/// looks as it always did.
class _ComposerSuggestionList<S> extends StatefulWidget {
  final ComposerCompletion<Object, S> completion;
  final Widget Function(BuildContext context, S suggestion, bool isHighlighted)
  itemBuilder;

  const _ComposerSuggestionList({
    required this.completion,
    required this.itemBuilder,
  });

  @override
  State<_ComposerSuggestionList<S>> createState() =>
      _ComposerSuggestionListState<S>();
}

class _ComposerSuggestionListState<S>
    extends State<_ComposerSuggestionList<S>> {
  final GlobalKey _highlightedItemKey = GlobalKey();

  /// The completion is changed in place, so the highlight it had at the
  /// previous build is remembered here.
  late int _shownHighlight;

  @override
  void initState() {
    super.initState();
    _shownHighlight = widget.completion.highlightedIndex;
    FocusManager.instance.addHighlightModeListener(_onHighlightModeChanged);
  }

  @override
  void didUpdateWidget(_ComposerSuggestionList<S> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previous = _shownHighlight;
    final current = widget.completion.highlightedIndex;
    _shownHighlight = current;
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
    final suggestions = widget.completion.suggestions;
    final highlightedIndex = widget.completion.highlightedIndex;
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
