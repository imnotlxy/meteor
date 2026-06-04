part of 'chat_room_page.dart';

class _ComposeBar extends StatelessWidget {
  final TextEditingController textController;
  final FocusNode focusNode;
  final bool canSend;
  final bool isPickingImages;
  final ChatMessage? replyingToMessage;
  final double chatFontScale;
  final VoidCallback onSend;
  final Future<void> Function() onPickImages;
  final VoidCallback onCancelReply;

  const _ComposeBar({
    required this.textController,
    required this.focusNode,
    required this.canSend,
    required this.isPickingImages,
    required this.replyingToMessage,
    required this.chatFontScale,
    required this.onSend,
    required this.onPickImages,
    required this.onCancelReply,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surface,
        border: Border(
          top: BorderSide(
            color: colorScheme.outlineVariant.withValues(alpha: 0.35),
          ),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (replyingToMessage != null) ...[
                _ReplyPreview(
                  message: replyingToMessage!,
                  chatFontScale: chatFontScale,
                  onCancel: onCancelReply,
                ),
                const SizedBox(height: 8),
              ],
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _AttachmentButton(
                    isPickingImages: isPickingImages,
                    onPickImages: onPickImages,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: _ComposeInputField(
                      textController: textController,
                      focusNode: focusNode,
                      canSend: canSend,
                      chatFontScale: chatFontScale,
                      onSend: onSend,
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

class _ReplyPreview extends StatelessWidget {
  final ChatMessage message;
  final double chatFontScale;
  final VoidCallback onCancel;

  const _ReplyPreview({
    required this.message,
    required this.chatFontScale,
    required this.onCancel,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;

    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: colorScheme.outlineVariant.withValues(alpha: 0.45),
        ),
      ),
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      child: Row(
        children: [
          Container(
            width: 3,
            height: 38,
            decoration: BoxDecoration(
              color: colorScheme.primary,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(width: 10),
          Icon(Icons.reply_rounded, size: 18, color: colorScheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Replying to ${message.senderName}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _scaledChatTextStyleOrNull(
                    textTheme.labelMedium?.copyWith(
                      color: colorScheme.primary,
                      fontWeight: FontWeight.w700,
                    ),
                    chatFontScale,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  message.previewText,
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
            tooltip: 'Cancel reply',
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

class _AttachmentButton extends StatelessWidget {
  final bool isPickingImages;
  final Future<void> Function() onPickImages;

  const _AttachmentButton({
    required this.isPickingImages,
    required this.onPickImages,
  });

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      onPressed: isPickingImages ? null : () => _showAttachmentMenu(context),
      icon: isPickingImages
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

    final action = await showMenu<_AttachmentAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        offset.dx,
        offset.dy - 220,
        offset.dx + renderBox.size.width,
        offset.dy,
      ),
      items: const [
        PopupMenuItem(
          value: _AttachmentAction.image,
          child: _AttachmentMenuItem(
            icon: Icons.image_outlined,
            label: 'Image',
          ),
        ),
        PopupMenuItem(
          value: _AttachmentAction.video,
          child: _AttachmentMenuItem(
            icon: Icons.videocam_outlined,
            label: 'Video',
          ),
        ),
        PopupMenuItem(
          value: _AttachmentAction.file,
          child: _AttachmentMenuItem(
            icon: Icons.insert_drive_file_outlined,
            label: 'File',
          ),
        ),
        PopupMenuItem(
          value: _AttachmentAction.camera,
          child: _AttachmentMenuItem(
            icon: Icons.photo_camera_outlined,
            label: 'Camera',
          ),
        ),
      ],
    );
    if (action == _AttachmentAction.image) {
      await onPickImages();
    }
  }
}

class _ComposeInputField extends StatelessWidget {
  final TextEditingController textController;
  final FocusNode focusNode;
  final bool canSend;
  final double chatFontScale;
  final VoidCallback onSend;

  const _ComposeInputField({
    required this.textController,
    required this.focusNode,
    required this.canSend,
    required this.chatFontScale,
    required this.onSend,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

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
            child: _MessageTextField(
              textController: textController,
              focusNode: focusNode,
              chatFontScale: chatFontScale,
            ),
          ),
          _SendMessageButton(canSend: canSend, onSend: onSend),
        ],
      ),
    );
  }
}

class _MessageTextField extends StatelessWidget {
  final TextEditingController textController;
  final FocusNode focusNode;
  final double chatFontScale;

  const _MessageTextField({
    required this.textController,
    required this.focusNode,
    required this.chatFontScale,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return TextField(
      controller: textController,
      focusNode: focusNode,
      minLines: 1,
      maxLines: 3,
      keyboardType: TextInputType.multiline,
      textInputAction: TextInputAction.newline,
      decoration: InputDecoration(
        hintText: 'Write a message',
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
    );
  }
}

class _SendMessageButton extends StatelessWidget {
  final bool canSend;
  final VoidCallback onSend;

  const _SendMessageButton({required this.canSend, required this.onSend});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(right: 2),
      child: IconButton(
        onPressed: canSend ? onSend : null,
        icon: const Icon(Icons.arrow_upward_rounded),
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

class _AttachmentMenuItem extends StatelessWidget {
  final IconData icon;
  final String label;

  const _AttachmentMenuItem({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [Icon(icon, size: 20), const SizedBox(width: 12), Text(label)],
    );
  }
}

enum _AttachmentAction { image, video, file, camera }
