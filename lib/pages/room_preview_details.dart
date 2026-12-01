import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/services/account_scope.dart';

typedef RoomPreviewLoad = Future<RoomPreview> Function(
  String roomIdOrAlias, {
  List<String> via,
});

/// The room's avatar, name and address at the top of a room preview.
class RoomPreviewHeader extends StatelessWidget {
  final String name;
  final String? avatarUrl;
  final bool isSpace;
  final String? address;

  const RoomPreviewHeader({
    super.key,
    required this.name,
    required this.avatarUrl,
    required this.isSpace,
    required this.address,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final address = this.address;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Avatar(name: name, avatarUrl: avatarUrl, radius: 40, isSpace: isSpace),
        const SizedBox(height: 12),
        Text(
          name,
          textAlign: TextAlign.center,
          style: textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w600),
        ),
        if (address != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: SelectableText(
              isSpace ? context.l10n.discoverSpaceSubtitle(address) : address,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
      ],
    );
  }
}

/// What a room preview shows below the room's name: its topic, how many
/// people are in it and, when anyone may read it, its recent messages. Shows
/// nothing of what the server would not tell; the room can be joined all
/// the same, so no failure is worth a word here.
class RoomPreviewDetails extends StatefulWidget {
  final String roomIdOrAlias;
  final List<String> via;

  /// The room the messages are of, for their media; [roomIdOrAlias] until
  /// it is known.
  final String roomId;

  /// That of the account when null.
  final RoomPreviewLoad? load;

  const RoomPreviewDetails({
    super.key,
    required this.roomIdOrAlias,
    required this.roomId,
    this.via = const [],
    this.load,
  });

  @override
  State<RoomPreviewDetails> createState() => _RoomPreviewDetailsState();
}

class _RoomPreviewDetailsState extends State<RoomPreviewDetails> {
  /// A failed load leaves the snapshot without data, so it shows nothing.
  late final Future<RoomPreview> _preview =
      (widget.load ?? context.account.hub.previewRoom)(
        widget.roomIdOrAlias,
        via: widget.via,
      );

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<RoomPreview>(
      future: _preview,
      builder: (context, snapshot) {
        final preview = snapshot.data;
        if (preview == null) {
          return const SizedBox.shrink();
        }
        return _RoomPreviewBody(roomId: widget.roomId, preview: preview);
      },
    );
  }
}

class _RoomPreviewBody extends StatelessWidget {
  final String roomId;
  final RoomPreview preview;

  const _RoomPreviewBody({required this.roomId, required this.preview});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final topic = preview.topic;
    final joinedMembers = preview.joinedMembers;
    final history = preview.history ?? const [];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (joinedMembers != null)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              l10n.roomDetailsMemberCount(joinedMembers),
              key: const ValueKey('room-preview-members'),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (topic != null)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: SelectableText(
              topic,
              key: const ValueKey('room-preview-topic'),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium,
            ),
          ),
        if (history.isNotEmpty) ...[
          const SizedBox(height: 20),
          Text(
            l10n.roomPreviewRecentMessages,
            style: textTheme.titleSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          DecoratedBox(
            key: const ValueKey('room-preview-history'),
            decoration: BoxDecoration(
              color: colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
              child: ReadOnlyMessageHistory(roomId: roomId, messages: history),
            ),
          ),
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              l10n.roomPreviewJoinToTakePart,
              textAlign: TextAlign.center,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ],
    );
  }
}
