/// The pinned messages of a room: the banner above the timeline and the page
/// listing all of them.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/status_view.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/pages/chat_room/message_time.dart';

part 'pinned_messages_banner.dart';

/// Lists every pinned message of a room, most recent pin first, and pops with
/// the event id of the message to jump to in the timeline.
class PinnedMessagesPage extends StatefulWidget {
  final String roomId;
  final PinnedMessages initialPinnedMessages;

  const PinnedMessagesPage({
    super.key,
    required this.roomId,
    required this.initialPinnedMessages,
  });

  @override
  State<PinnedMessagesPage> createState() => _PinnedMessagesPageState();
}

class _PinnedMessagesPageState extends State<PinnedMessagesPage> {
  late PinnedMessages _pinnedMessages = widget.initialPinnedMessages;
  late final StreamSubscription<PinnedMessages> _subscription;
  final Set<String> _unpinningEventIds = {};

  @override
  void initState() {
    super.initState();
    _subscription = HubEvents.pinnedMessages
        .where((pinned) => pinned.roomId == widget.roomId)
        .listen((pinned) => setState(() => _pinnedMessages = pinned));
  }

  @override
  void dispose() {
    _subscription.cancel();
    super.dispose();
  }

  Future<void> _unpin(String eventId) async {
    setState(() => _unpinningEventIds.add(eventId));
    try {
      await Hub.unpinMessage(widget.roomId, eventId);
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, context.l10n.messageUnpinFailed, error);
      }
    } finally {
      if (mounted) {
        setState(() => _unpinningEventIds.remove(eventId));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final pins = _pinnedMessages.newestFirst;
    final l10n = context.l10n;
    final title = pins.isEmpty
        ? l10n.pinnedMessagesTitle
        : l10n.pinnedMessagesCount(pins.length);

    return Scaffold(
      appBar: AppBar(title: Text(title)),
      body: pins.isEmpty
          ? StatusView(
              icon: Icons.push_pin_outlined,
              title: context.l10n.pinnedMessagesEmptyTitle,
              message: context.l10n.pinnedMessagesEmptyDetail,
            )
          : ContentWidthPadding(
              padding: EdgeInsets.zero,
              builder: (context, padding) => ListView.separated(
                padding: padding,
                itemCount: pins.length,
                separatorBuilder: (context, index) =>
                    const Divider(height: 1, indent: 72),
                itemBuilder: (context, index) {
                  final pinned = pins[index];
                  return _PinnedMessageTile(
                    roomId: widget.roomId,
                    pinned: pinned,
                    preview: _pinnedMessages.previewTextOf(pinned, l10n),
                    canUnpin: _pinnedMessages.canPin,
                    isUnpinning: _unpinningEventIds.contains(pinned.eventId),
                    onTap: pinned.message == null
                        ? null
                        : () => Navigator.of(context).pop(pinned.eventId),
                    onUnpin: () => _unpin(pinned.eventId),
                  );
                },
              ),
            ),
    );
  }
}

class _PinnedMessageTile extends StatelessWidget {
  final String roomId;
  final PinnedMessage pinned;
  final String preview;
  final bool canUnpin;
  final bool isUnpinning;
  final VoidCallback? onTap;
  final VoidCallback onUnpin;

  const _PinnedMessageTile({
    required this.roomId,
    required this.pinned,
    required this.preview,
    required this.canUnpin,
    required this.isUnpinning,
    required this.onTap,
    required this.onUnpin,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final message = pinned.message;
    final imageSource = message?.previewImageSource(revealed: false);

    return ListTile(
      onTap: onTap,
      leading: message == null
          ? CircleAvatar(
              backgroundColor: colorScheme.surfaceContainerHighest,
              foregroundColor: colorScheme.onSurfaceVariant,
              child: Icon(
                pinned.isRedacted
                    ? Icons.delete_outline
                    : Icons.help_outline_rounded,
              ),
            )
          : Avatar(
              name: message.senderName,
              avatarUrl: message.senderAvatarUrl,
              roomId: roomId,
              radius: 20,
            ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              message?.senderName ?? context.l10n.pinnedMessageFallbackTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (message != null)
            Text(
              context.l10n.pinnedMessageDateTime(
                formatDaySeparatorLabel(
                  message.timestamp,
                  DateTime.now(),
                  context.l10n,
                ),
                formatMessageTime(message.timestamp),
              ),
              style: Theme.of(context).textTheme.labelSmall
                  ?.copyWith(color: colorScheme.onSurfaceVariant),
            ),
        ],
      ),
      subtitle: message != null && imageSource != null
          ? _PinnedPicturePreview(
              roomId: roomId,
              message: message,
              imageSource: imageSource,
              extent: 40,
              gap: 8,
              fallbackText: preview,
              textBuilder: (text) => Text(
                text ?? '',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            )
          : Text(preview, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: !canUnpin
          ? null
          : isUnpinning
          ? const Padding(
              padding: EdgeInsets.all(14),
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : TextButton.icon(
              onPressed: onUnpin,
              icon: const Icon(Icons.push_pin_outlined, size: 18),
              label: Text(context.l10n.pinnedUnpin),
            ),
    );
  }
}

/// A pin's picture followed by its text, for the banner and the pinned
/// messages page. While the picture shows, it stands in for "Image" or
/// "Sticker", so [textBuilder] gets only the caption, or null without one;
/// once it has failed to load, [fallbackText] names the media again.
class _PinnedPicturePreview extends StatelessWidget {
  final String roomId;
  final ChatMessage message;
  final String imageSource;
  final double extent;
  final double gap;
  final String fallbackText;
  final Widget Function(String? text) textBuilder;

  const _PinnedPicturePreview({
    required this.roomId,
    required this.message,
    required this.imageSource,
    required this.extent,
    required this.gap,
    required this.fallbackText,
    required this.textBuilder,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: MediaPreviewPolicy.instance,
      builder: (context, _) =>
          isMediaPreviewHidden(
            roomId: roomId,
            messageId: message.id,
            isOwn: message.isMe,
          )
          ? textBuilder(fallbackText)
          : _picture(context),
    );
  }

  Widget _picture(BuildContext context) {
    return MessageImageFailureBuilder(
      roomId: roomId,
      imageSource: imageSource,
      builder: (context, hasFailed) => Row(
        children: [
          Semantics(
            // The fallback text names the kind of picture only when there
            // is no caption to show instead.
            label: hasFailed && fallbackText == message.imageLabel(context.l10n)
                ? null
                : message.imageLabel(context.l10n),
            excludeSemantics: true,
            child: MessageImagePreview(
              roomId: roomId,
              imageSource: imageSource,
              imageThumbnailSource: message.image?.thumbnailSource,
              blurhash: message.image?.blurhash,
              width: extent,
              height: extent,
              borderRadius: BorderRadius.circular(4),
            ),
          ),
          SizedBox(width: gap),
          Expanded(
            child: textBuilder(
              hasFailed ? fallbackText : message.captionBesideImage,
            ),
          ),
        ],
      ),
    );
  }
}
