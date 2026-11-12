import 'package:intl/intl.dart' show DateFormat;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/media_preview_gate.dart';
import 'package:meteor/widgets/message_image_preview.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/widgets/video_thumbnail.dart';

/// The room a result of a search across rooms was found in, which then
/// heads the result in place of the sender.
typedef SearchResultRoom = ({String name, String? avatarUrl, bool isSpace});

/// One message a search found: who sent it and when, and its text with the
/// words searched for marked. With [room], also where it was found.
class MessageSearchResultTile extends StatelessWidget {
  final String roomId;
  final SearchResultRoom? room;
  final ChatMessage message;
  final String query;
  final double chatFontScale;
  final bool isHighlighted;
  final bool isPreparing;
  final bool isUnavailable;
  final VoidCallback onTap;

  /// Narrows the search to the sender of this message. With it, a long
  /// press or a right click opens a menu that offers to.
  final VoidCallback? onShowOnlySender;

  const MessageSearchResultTile({
    super.key,
    required this.isHighlighted,
    required this.roomId,
    this.room,
    required this.message,
    required this.query,
    required this.chatFontScale,
    this.isPreparing = false,
    this.isUnavailable = false,
    required this.onTap,
    this.onShowOnlySender,
  });

  Future<void> _showMenu(
    BuildContext context,
    Offset globalPosition,
    VoidCallback onShowOnlySender,
  ) async {
    final chosen = await showPopDialogMenu<VoidCallback>(
      context: context,
      position: RelativeRect.fromLTRB(
        globalPosition.dx,
        globalPosition.dy,
        globalPosition.dx,
        globalPosition.dy,
      ),
      items: [
        PopDialogMenuItem(
          value: onShowOnlySender,
          icon: Icons.person_search_outlined,
          label: context.l10n.messageSearchOnlyThisSender,
        ),
      ],
    );
    chosen?.call();
  }

  void _showMenuAtCenter(BuildContext context, VoidCallback onShowOnlySender) {
    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) {
      return;
    }
    unawaited(
      _showMenu(
        context,
        box.localToGlobal(box.size.center(Offset.zero)),
        onShowOnlySender,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tile = _buildTile(context);
    final onShowOnlySender = this.onShowOnlySender;
    if (onShowOnlySender == null) {
      return tile;
    }
    return Semantics(
      onLongPress: () => _showMenuAtCenter(context, onShowOnlySender),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapDown: (details) => unawaited(
          _showMenu(context, details.globalPosition, onShowOnlySender),
        ),
        onLongPressStart: (details) {
          HapticFeedback.mediumImpact();
          unawaited(
            _showMenu(context, details.globalPosition, onShowOnlySender),
          );
        },
        child: tile,
      ),
    );
  }

  Widget _buildTile(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final room = this.room;

    return ListTile(
      selected: isHighlighted,
      selectedTileColor: colorScheme.secondaryContainer,
      contentPadding: const EdgeInsetsDirectional.fromSTEB(16, 8, 16, 8),
      leading: room == null
          ? Avatar(
              name: message.senderName,
              avatarUrl: message.senderAvatarUrl,
              roomId: roomId,
              radius: 20,
            )
          : Avatar(
              name: room.name,
              avatarUrl: room.avatarUrl,
              roomId: roomId,
              isSpace: room.isSpace,
              radius: 20,
            ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              room?.name ?? message.senderName,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: _scaledTextStyleOrNull(
                textTheme.labelLarge?.copyWith(fontWeight: FontWeight.w600),
                chatFontScale,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Text(
            _formatSearchTimestamp(context.l10n, message.timestamp),
            style: _scaledTextStyleOrNull(
              textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
              chatFontScale,
            ),
          ),
        ],
      ),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (room != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: Text(
                  message.senderName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _scaledTextStyleOrNull(
                    textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurface,
                    ),
                    chatFontScale,
                  ),
                ),
              ),
            RichText(
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              text: _highlightedSnippet(
                context: context,
                text: _searchSnippet(context.l10n, message),
                query: query,
                chatFontScale: chatFontScale,
              ),
            ),
            if (isUnavailable) const _UnavailableResultNote(),
          ],
        ),
      ),
      trailing: isPreparing
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : _ResultThumbnail.of(roomId, message),
      onTap: onTap,
    );
  }
}

/// Most images and videos have no caption, so their picture is what tells
/// them apart. Spoilers get none: a search result would reveal them.
class _ResultThumbnail extends StatelessWidget {
  static const double _extent = 48;
  static const _borderRadius = BorderRadius.all(Radius.circular(4));

  final String roomId;
  final ChatMessage message;

  const _ResultThumbnail._(this.roomId, this.message);

  /// Spoiler images show no thumbnail; spoiler videos show a hidden one.
  static Widget? of(String roomId, ChatMessage message) {
    return switch (message.content) {
      ImageContent(spoiler: null) ||
      VideoContent() => _ResultThumbnail._(roomId, message),
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    return MediaPreviewGate(
      roomId: roomId,
      messageId: message.id,
      isOwn: message.isMe,
      kind: message.content is VideoContent
          ? HiddenMediaKind.video
          : HiddenMediaKind.image,
      width: _extent,
      height: _extent,
      revealsOnTap: false,
      builder: _thumbnail,
    );
  }

  Widget _thumbnail(BuildContext context) {
    return switch (message.content) {
      ImageContent(:final image) => MessageImagePreview(
        roomId: roomId,
        imageSource: image.source,
        imageThumbnailSource: image.thumbnailSource,
        blurhash: image.blurhash,
        width: _extent,
        height: _extent,
        borderRadius: _borderRadius,
        fit: BoxFit.cover,
      ),
      VideoContent(:final video, :final spoiler) => _videoThumbnail(
        video,
        isSpoiler: spoiler != null,
      ),
      _ => const SizedBox.shrink(),
    };
  }

  Widget _videoThumbnail(ChatMessageVideo video, {required bool isSpoiler}) {
    final showsStill = _showsVideoStill(message);
    return SizedBox.square(
      dimension: _extent,
      child: Stack(
        children: [
          VideoThumbnail(
            roomId: roomId,
            thumbnailSource: showsStill ? video.thumbnailSource : null,
            blurhash: isSpoiler ? null : video.blurhash,
            width: _extent,
            height: _extent,
            borderRadius: _borderRadius,
          ),
          if (showsStill)
            const PositionedDirectional(
              end: 2,
              bottom: 2,
              child: VideoBadge(duration: null),
            ),
        ],
      ),
    );
  }
}

/// Spoiler videos keep their still frame, and even its blurhash, hidden.
bool _showsVideoStill(ChatMessage message) => switch (message.content) {
  VideoContent(:final video, spoiler: null) => video.thumbnailSource != null,
  _ => false,
};

class _UnavailableResultNote extends StatelessWidget {
  const _UnavailableResultNote();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Icon(Icons.error_outline, size: 16, color: colorScheme.error),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              context.l10n.messageSearchResultUnavailable,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: colorScheme.error),
            ),
          ),
        ],
      ),
    );
  }
}

TextStyle? _scaledTextStyleOrNull(TextStyle? style, double fontScale) {
  if (style == null || (fontScale - 1).abs() < 0.005) {
    return style;
  }

  final fontSize = style.fontSize;
  if (fontSize == null) {
    return style;
  }

  return style.copyWith(fontSize: fontSize * fontScale);
}

TextSpan _highlightedSnippet({
  required BuildContext context,
  required String text,
  required String query,
  required double chatFontScale,
}) {
  final colorScheme = Theme.of(context).colorScheme;
  final baseStyle = _scaledTextStyleOrNull(
    Theme.of(context).textTheme.bodyMedium
        ?.copyWith(color: colorScheme.onSurfaceVariant),
    chatFontScale,
  );
  final highlightStyle = baseStyle?.copyWith(
    color: colorScheme.onSecondaryContainer,
    backgroundColor: colorScheme.secondaryContainer,
    fontWeight: FontWeight.w600,
  );
  final ranges = _highlightRanges(text, query);
  if (ranges.isEmpty) {
    return TextSpan(text: text, style: baseStyle);
  }

  final spans = <TextSpan>[];
  var cursor = 0;
  for (final range in ranges) {
    if (cursor < range.start) {
      spans.add(TextSpan(text: text.substring(cursor, range.start)));
    }
    spans.add(
      TextSpan(
        text: text.substring(range.start, range.end),
        style: highlightStyle,
      ),
    );
    cursor = range.end;
  }
  if (cursor < text.length) {
    spans.add(TextSpan(text: text.substring(cursor)));
  }

  return TextSpan(style: baseStyle, children: spans);
}

List<_TextRange> _highlightRanges(String text, String query) {
  final normalizedText = text.toLowerCase();
  final terms = _searchTerms(query.toLowerCase());
  final ranges = <_TextRange>[];

  for (final term in terms) {
    var start = 0;
    while (start < normalizedText.length) {
      final index = normalizedText.indexOf(term, start);
      if (index < 0) {
        break;
      }
      ranges.add(_TextRange(index, index + term.length));
      start = index + term.length;
    }
  }

  ranges.sort((a, b) {
    final startComparison = a.start.compareTo(b.start);
    if (startComparison != 0) {
      return startComparison;
    }
    return b.end.compareTo(a.end);
  });

  final merged = <_TextRange>[];
  for (final range in ranges) {
    if (merged.isEmpty || range.start > merged.last.end) {
      merged.add(range);
      continue;
    }
    if (range.end > merged.last.end) {
      merged[merged.length - 1] = _TextRange(merged.last.start, range.end);
    }
  }

  return merged;
}

List<String> _searchTerms(String query) {
  final terms = query
      .split(RegExp(r'\s+'))
      .map((term) => term.trim())
      .where((term) => term.isNotEmpty)
      .toList(growable: false);
  return terms.isEmpty && query.trim().isNotEmpty ? [query.trim()] : terms;
}

class _TextRange {
  final int start;
  final int end;

  const _TextRange(this.start, this.end);
}

String _searchSnippet(AppLocalizations l10n, ChatMessage message) {
  final body = message.body.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (body.isNotEmpty) {
    return body;
  }
  if (message.content case VideoContent(:final file, :final video)) {
    // Without its still frame, the file name is what tells a video apart.
    if (!_showsVideoStill(message)) {
      return l10n.messageSearchVideoWithName(file.name);
    }
    if (video.duration case final duration?) {
      return l10n.messageSearchVideoWithDuration(formatMediaDuration(duration));
    }
    return l10n.messagePreviewVideo;
  }
  return message.previewText(l10n);
}

String _formatSearchTimestamp(AppLocalizations l10n, DateTime timestamp) {
  final now = DateTime.now();
  final isToday =
      timestamp.year == now.year &&
      timestamp.month == now.month &&
      timestamp.day == now.day;
  final time = '${_twoDigit(timestamp.hour)}:${_twoDigit(timestamp.minute)}';
  if (isToday) {
    return time;
  }

  return '${DateFormat.Md(l10n.localeName).format(timestamp)} $time';
}

String _twoDigit(int value) => value.toString().padLeft(2, '0');
