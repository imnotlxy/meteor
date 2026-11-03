import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/highlighted_item_reveal.dart';

/// Quick switcher: a keyboard-driven dialog that finds a joined room by
/// name, alias or member name and pops the chosen [RoomSummary].
Future<RoomSummary?> showRoomSwitcher(
  BuildContext context, {
  required List<RoomSummary> rooms,
  required List<String> recentRoomIds,
  String? currentRoomId,
}) {
  return showDialog<RoomSummary>(
    context: context,
    builder: (context) => RoomSwitcherDialog(
      rooms: rooms,
      recentRoomIds: recentRoomIds,
      currentRoomId: currentRoomId,
    ),
  );
}

const int _emptyQueryResultCount = 8;
const int _maxResultCount = 50;

/// Orders [rooms] for the switcher.
///
/// Invites are left out: like in the room list, they are not opened but
/// accepted or declined from their tile.
///
/// Without a query the most recently opened rooms come first, topped up with
/// the room list's own order. With a query only matching rooms remain, best
/// match first; ties keep recency and then the room list's order.
List<RoomSummary> rankSwitcherRooms(
  List<RoomSummary> rooms,
  String query, {
  List<String> recentRoomIds = const [],
  String? currentRoomId,
}) {
  final candidates = [
    for (final room in rooms)
      if (!room.isSpace && !room.isInvited && room.id != currentRoomId) room,
  ];
  final recency = {for (final (index, id) in recentRoomIds.indexed) id: index};
  int recencyRank(RoomSummary room) => recency[room.id] ?? recency.length;

  final normalizedQuery = query.trim().toLowerCase();
  if (normalizedQuery.isEmpty) {
    final ordered = candidates.indexed.toList()
      ..sort((a, b) {
        final byRecency = recencyRank(a.$2).compareTo(recencyRank(b.$2));
        return byRecency != 0 ? byRecency : a.$1.compareTo(b.$1);
      });
    return [for (final (_, room) in ordered.take(_emptyQueryResultCount)) room];
  }

  final scored = <(int, int, RoomSummary)>[
    for (final (index, room) in candidates.indexed)
      if (switcherMatchScore(room, normalizedQuery) case final score?)
        (score, index, room),
  ];
  scored.sort((a, b) {
    final byScore = b.$1.compareTo(a.$1);
    if (byScore != 0) return byScore;
    final byRecency = recencyRank(a.$3).compareTo(recencyRank(b.$3));
    return byRecency != 0 ? byRecency : a.$2.compareTo(b.$2);
  });
  return [for (final (_, _, room) in scored.take(_maxResultCount)) room];
}

/// How well [normalizedQuery] matches [room]; null when it does not.
///
/// The room name weighs more than aliases, member names and the direct chat
/// partner's user ID, so a room named after the query beats one that merely
/// has a member of that name.
int? switcherMatchScore(RoomSummary room, String normalizedQuery) {
  int? best;
  void consider(String? text, int bonus) {
    if (text == null) return;
    final score = _textMatchScore(text.toLowerCase(), normalizedQuery);
    if (score == null) return;
    final total = score + bonus;
    if (best == null || total > best!) best = total;
  }

  consider(room.name, 5);
  for (final alias in room.aliases) {
    consider(alias, 0);
  }
  for (final name in room.heroNames) {
    consider(name, 0);
  }
  consider(room.directUserId, 0);
  return best;
}

final RegExp _wordSeparator = RegExp(r'[\s\-_.:#@!/]');

int? _textMatchScore(String text, String query) {
  if (text == query) return 100;
  if (text.startsWith(query)) return 80;
  if (!text.contains(query)) {
    return _isSubsequence(text, query) ? 20 : null;
  }
  final startsAWord = _wordSeparator
      .allMatches(text)
      .any((separator) => text.startsWith(query, separator.end));
  return startsAWord ? 60 : 40;
}

bool _isSubsequence(String text, String query) {
  final wanted = query.runes.toList();
  var next = 0;
  for (final char in text.runes) {
    if (next == wanted.length) break;
    if (char == wanted[next]) next++;
  }
  return next == wanted.length;
}

/// The switcher's dialog; public so tests can pump it without a navigator
/// round trip.
class RoomSwitcherDialog extends StatefulWidget {
  final List<RoomSummary> rooms;
  final List<String> recentRoomIds;
  final String? currentRoomId;

  const RoomSwitcherDialog({
    super.key,
    required this.rooms,
    required this.recentRoomIds,
    this.currentRoomId,
  });

  @override
  State<RoomSwitcherDialog> createState() => _RoomSwitcherDialogState();
}

class _RoomSwitcherDialogState extends State<RoomSwitcherDialog> {
  final TextEditingController _queryController = TextEditingController();
  final ScrollController _scrollController = ScrollController();
  late final HighlightedItemRevealer _highlightReveal = HighlightedItemRevealer(
    _scrollController,
  );
  late List<RoomSummary> _results = _rank('');
  int _highlightedIndex = 0;

  @override
  void dispose() {
    _queryController.dispose();
    _highlightReveal.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  List<RoomSummary> _rank(String query) => rankSwitcherRooms(
    widget.rooms,
    query,
    recentRoomIds: widget.recentRoomIds,
    currentRoomId: widget.currentRoomId,
  );

  void _onQueryChanged(String query) {
    setState(() {
      _results = _rank(query);
      _highlightedIndex = 0;
    });
    _highlightReveal.resetToTop();
  }

  void _moveHighlight(int delta) {
    if (_results.isEmpty) return;
    setState(() {
      _highlightedIndex = (_highlightedIndex + delta) % _results.length;
    });
    _highlightReveal.reveal(
      index: _highlightedIndex,
      itemCount: _results.length,
    );
  }

  void _openHighlighted() {
    if (_results.isEmpty) return;
    Navigator.of(context).pop(_results[_highlightedIndex]);
  }

  KeyEventResult _handleQueryKey(FocusNode node, KeyEvent event) {
    if (_queryController.value.isImeComposing) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _moveHighlight(1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      _moveHighlight(-1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      if (event is KeyDownEvent) _openHighlighted();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final screenHeight = MediaQuery.sizeOf(context).height;

    return Dialog(
      alignment: Alignment.topCenter,
      insetPadding: EdgeInsets.fromLTRB(24, screenHeight * 0.12, 24, 24),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 560,
          maxHeight: screenHeight * 0.6,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
              child: Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _handleQueryKey,
                child: TextField(
                  controller: _queryController,
                  autofocus: true,
                  onChanged: _onQueryChanged,
                  // Enter normally arrives as a key event handled above; this
                  // covers input methods that submit through the text input.
                  onSubmitted: (_) => _openHighlighted(),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: l10n.roomSwitcherHint,
                    border: InputBorder.none,
                  ),
                ),
              ),
            ),
            Divider(height: 1, color: colorScheme.outlineVariant),
            Flexible(
              child: _results.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        l10n.roomSwitcherNoResults,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: colorScheme.onSurfaceVariant),
                      ),
                    )
                  : SingleChildScrollView(
                      controller: _scrollController,
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (final (index, room) in _results.indexed)
                            _RoomSwitcherTile(
                              key: index == _highlightedIndex
                                  ? _highlightReveal.itemKey
                                  : ValueKey(room.id),
                              room: room,
                              isHighlighted: index == _highlightedIndex,
                              onTap: () => Navigator.of(context).pop(room),
                            ),
                        ],
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _RoomSwitcherTile extends StatelessWidget {
  final RoomSummary room;
  final bool isHighlighted;
  final VoidCallback onTap;

  const _RoomSwitcherTile({
    super.key,
    required this.room,
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final detail = room.aliases.firstOrNull ?? room.directUserId;
    return ListTile(
      dense: true,
      selected: isHighlighted,
      selectedTileColor: colorScheme.secondaryContainer,
      selectedColor: colorScheme.onSecondaryContainer,
      leading: Avatar(
        name: room.name,
        avatarUrl: room.avatarUrl,
        roomId: room.id,
        radius: 16,
      ),
      title: Text(room.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: detail == null
          ? null
          : Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: room.unreadCount > 0
          ? Badge(
              label: Text('${room.unreadCount}'),
              backgroundColor: room.unreadMentionsCount > 0
                  ? colorScheme.error
                  : colorScheme.primary,
              textColor: room.unreadMentionsCount > 0
                  ? colorScheme.onError
                  : colorScheme.onPrimary,
            )
          : null,
      onTap: onTap,
    );
  }
}
