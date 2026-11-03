import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Picks joined rooms and spaces to add to [space] as children. Direct chats
/// are left out: they belong to two people, not to a community.
///
/// Pops with `true` once the rooms were added.
class AddSpaceRoomsPage extends StatefulWidget {
  final SpaceRoom space;

  /// Children already listed in the space, which are not offered again.
  final Set<String> existingChildIds;

  const AddSpaceRoomsPage({
    super.key,
    required this.space,
    required this.existingChildIds,
  });

  @override
  State<AddSpaceRoomsPage> createState() => _AddSpaceRoomsPageState();
}

class _AddSpaceRoomsPageState extends State<AddSpaceRoomsPage> {
  List<RoomSummary>? _candidates;
  final Set<String> _selectedIds = <String>{};
  String _query = '';
  bool _isAdding = false;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCandidates());
  }

  Future<void> _loadCandidates() async {
    List<RoomSummary> rooms;
    try {
      rooms = await Hub.roomList();
    } on HubException {
      rooms = const [];
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _candidates =
          rooms
              .where(
                (room) =>
                    !room.isInvited &&
                    !room.isDirect &&
                    room.id != widget.space.roomId &&
                    !widget.existingChildIds.contains(room.id),
              )
              .toList()
            ..sort(_compareCandidates);
    });
  }

  /// Rooms come first, since nesting spaces is the rarer case.
  static int _compareCandidates(RoomSummary a, RoomSummary b) {
    if (a.isSpace != b.isSpace) {
      return a.isSpace ? 1 : -1;
    }
    return a.name.toLowerCase().compareTo(b.name.toLowerCase());
  }

  List<RoomSummary> get _visibleCandidates {
    final candidates = _candidates ?? const <RoomSummary>[];
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) {
      return candidates;
    }
    return candidates
        .where((room) => room.name.toLowerCase().contains(query))
        .toList(growable: false);
  }

  void _toggle(String roomId) {
    setState(() {
      if (!_selectedIds.remove(roomId)) {
        _selectedIds.add(roomId);
      }
    });
  }

  Future<void> _addSelected() async {
    setState(() => _isAdding = true);
    try {
      final result = await Hub.addRoomsToSpace(
        widget.space.roomId,
        _selectedIds.toList(),
      );
      if (!mounted) return;
      final error = result.error;
      if (error == null) {
        Navigator.of(context).pop(true);
        return;
      }
      // Only the rooms that failed stay selected, so retrying does not add
      // the others again.
      final added = result.addedRoomIds.toSet();
      setState(() {
        _isAdding = false;
        _selectedIds.removeAll(added);
        _candidates = _candidates
            ?.where((room) => !added.contains(room.id))
            .toList(growable: false);
      });
      _showAddFailure(error);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() => _isAdding = false);
      _showAddFailure(error);
    }
  }

  void _showAddFailure(HubException error) {
    showHubErrorSnackBar(
      context,
      context.l10n.spaceAddRoomsFailed,
      error,
      kind: ErrorVisibility.essential,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(
        title: Text(l10n.spaceAddToSpaceTitle(widget.space.name)),
        actions: [
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 12),
            child: FilledButton(
              onPressed: _selectedIds.isEmpty || _isAdding
                  ? null
                  : _addSelected,
              child: _isAdding
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(l10n.spaceAddRoomsAction(_selectedIds.length)),
            ),
          ),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: SearchBar(
              hintText: l10n.roomSearchHint,
              leading: const Icon(Icons.search),
              onChanged: (query) => setState(() => _query = query),
            ),
          ),
          Expanded(child: _buildList(l10n)),
        ],
      ),
    );
  }

  Widget _buildList(AppLocalizations l10n) {
    if (_candidates == null) {
      return const Center(child: CircularProgressIndicator());
    }
    final rooms = _visibleCandidates;
    if (rooms.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            l10n.spaceAddRoomsEmpty,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return ListView.builder(
      itemCount: rooms.length,
      itemBuilder: (context, index) {
        final room = rooms[index];
        return CheckboxListTile(
          key: ValueKey(room.id),
          value: _selectedIds.contains(room.id),
          onChanged: _isAdding ? null : (_) => _toggle(room.id),
          secondary: Avatar(
            name: room.name,
            avatarUrl: room.avatarUrl,
            roomId: room.id,
            isSpace: room.isSpace,
          ),
          title: Text(room.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: room.isSpace ? Text(l10n.spaceRoomFactSpace) : null,
        );
      },
    );
  }
}
