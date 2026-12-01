
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/spaces/add_space_rooms_model.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/services/account_scope.dart';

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

class _AddSpaceRoomsPageState extends State<AddSpaceRoomsPage>
    with AccountScoped {
  late final AddSpaceRoomsModel _model;

  @override
  void initState() {
    super.initState();
    _model =
        AddSpaceRoomsModel(
            hub,
            spaceId: widget.space.roomId,
            existingChildIds: widget.existingChildIds,
          )
          ..addListener(() => setState(() {}))
          ..onReport = (report, error) => switch (report) {
            AddSpaceRoomsReport.added => Navigator.of(context).pop(true),
            AddSpaceRoomsReport.addFailed => _showAddFailure(error!),
          };
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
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
              onPressed: _model.selectedCount == 0 || _model.isAdding
                  ? null
                  : _model.addSelected,
              child: _model.isAdding
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : Text(l10n.spaceAddRoomsAction(_model.selectedCount)),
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
              onChanged: (query) => _model.query = query,
            ),
          ),
          Expanded(child: _buildList(l10n)),
        ],
      ),
    );
  }

  Widget _buildList(AppLocalizations l10n) {
    final rooms = _model.visibleCandidates;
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
          value: _model.isSelected(room.id),
          onChanged: _model.isAdding ? null : (_) => _model.toggle(room.id),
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
