import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/interrupted_room_folder_save.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folders.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';

/// What the user asks to save in the folder editor: the folder is to be named
/// [name], with [addedRoomIds] going in and [removedRoomIds] going out.
class RoomFolderSave {
  final String name;
  final Set<String> addedRoomIds;
  final Set<String> removedRoomIds;

  const RoomFolderSave({
    required this.name,
    required this.addedRoomIds,
    required this.removedRoomIds,
  });
}

/// Stores [RoomFolderSave], resolving to why it failed, or null once stored.
typedef RoomFolderSaver = Future<HubException?> Function(
  RoomFolderSave save,
  CommandCancellation cancellation,
);

/// Opens the editor for folder [folderName], or for a new folder when it is
/// null: a full-screen dialog on narrow layouts and a dialog on wide ones,
/// as the Material 3 guidance for forms suggests. It stays open until [onSave]
/// succeeds, so that a failed save loses nothing the user entered.
///
/// [rooms] are the chats that can go in the folder, in the order to offer
/// them; [folderNames] are all existing folders, whose names are taken.
/// [interrupted] is a rename of this folder to carry on with.
Future<void> showRoomFolderEditor(
  BuildContext context, {
  String? folderName,
  required List<RoomSummary> rooms,
  required List<String> folderNames,
  InterruptedRoomFolderSave? interrupted,
  required RoomFolderSaver onSave,
  required VoidCallback onDelete,
}) {
  final page = RoomFolderEditorPage(
    folderName: folderName,
    rooms: rooms,
    folderNames: folderNames,
    interrupted: interrupted,
    onSave: onSave,
    onDelete: onDelete,
  );
  if (MediaQuery.widthOf(context) < kTwoPaneBreakpoint) {
    return Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (context) => page,
      ),
    );
  }
  return showDialog<void>(
    context: context,
    builder: (context) => Dialog(
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 720),
        child: page,
      ),
    ),
  );
}

/// Asks before deleting folder [name], which takes it off every room.
Future<bool> confirmDeleteRoomFolder(BuildContext context, String name) async {
  final l10n = context.l10n;
  final colorScheme = Theme.of(context).colorScheme;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.folder_delete_outlined),
      title: Text(l10n.roomFolderDeleteTitle(name)),
      content: Text(l10n.roomFolderDeleteMessage),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.delete),
        ),
      ],
    ),
  );
  return confirmed == true;
}

/// Names a custom folder and picks the chats in it. Saving keeps the page
/// open until [onSave] is done: the name may turn out to be taken by a folder
/// that appeared meanwhile, and then the user only needs to change the name.
class RoomFolderEditorPage extends StatefulWidget {
  final String? folderName;
  final List<RoomSummary> rooms;
  final List<String> folderNames;
  final InterruptedRoomFolderSave? interrupted;
  final RoomFolderSaver onSave;
  final VoidCallback onDelete;

  const RoomFolderEditorPage({
    super.key,
    this.folderName,
    required this.rooms,
    required this.folderNames,
    this.interrupted,
    required this.onSave,
    required this.onDelete,
  });

  @override
  State<RoomFolderEditorPage> createState() => _RoomFolderEditorPageState();
}

class _RoomFolderEditorPageState extends State<RoomFolderEditorPage> {
  late final TextEditingController _nameController = TextEditingController(
    text: widget.interrupted?.name ?? widget.folderName,
  );
  late final Set<String> _initialRoomIds = {
    for (final room in widget.rooms)
      if (widget.folderName != null && room.folders.contains(widget.folderName))
        room.id,
  };
  late final Set<String> _selectedRoomIds = {
    ..._initialRoomIds,
    ...?widget.interrupted?.addedRoomIds,
  }..removeAll(widget.interrupted?.removedRoomIds ?? const []);

  /// The folder's rooms come first, so editing starts from what it holds.
  late final List<RoomSummary> _candidates = [
    ...widget.rooms.where((room) => _initialRoomIds.contains(room.id)),
    ...widget.rooms.where((room) => !_initialRoomIds.contains(room.id)),
  ];
  String _query = '';

  /// Names the save found taken, in lower case; [RoomFolderEditorPage.folderNames]
  /// knows only the folders from when the editor opened.
  final Set<String> _takenNames = {};
  bool _isSaving = false;

  /// Saving goes on for as long as the server fails, so leaving gives up on
  /// it; what it reached by then stays, and saving again carries on.
  CommandCancellation? _saving;
  HubException? _saveError;

  bool get _isEditing => widget.folderName != null;

  @override
  void initState() {
    super.initState();
    _nameController.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _saving?.cancel();
    _nameController.dispose();
    super.dispose();
  }

  String get _name => _nameController.text.trim();

  String? _nameError(AppLocalizations l10n) {
    final name = _name;
    if (isRoomFolderNameTooLong(name)) {
      return l10n.roomFolderNameTooLong;
    }
    final isTaken =
        _takenNames.contains(name.toLowerCase()) ||
        widget.folderNames.any(
          (folder) =>
              folder != widget.folderName &&
              folder != widget.interrupted?.name &&
              folder.toLowerCase() == name.toLowerCase(),
        );
    return isTaken ? l10n.roomFolderNameTaken : null;
  }

  bool _canSave(AppLocalizations l10n) {
    if (_isSaving ||
        _name.isEmpty ||
        _nameError(l10n) != null ||
        _selectedRoomIds.isEmpty) {
      return false;
    }
    return _name != widget.folderName ||
        !setEquals(_selectedRoomIds, _initialRoomIds);
  }

  void _toggle(String roomId) {
    setState(() {
      if (!_selectedRoomIds.remove(roomId)) {
        _selectedRoomIds.add(roomId);
      }
    });
  }

  Future<void> _save() async {
    final name = _name;
    setState(() {
      _isSaving = true;
      _saveError = null;
    });
    final saving = _saving = CommandCancellation();
    final error = await widget.onSave(
      RoomFolderSave(
        name: name,
        addedRoomIds: _selectedRoomIds.difference(_initialRoomIds),
        removedRoomIds: _initialRoomIds.difference(_selectedRoomIds),
      ),
      saving,
    );
    if (!mounted) {
      return;
    }
    _saving = null;
    if (error == null) {
      setState(() => _isSaving = false);
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _isSaving = false;
      if (error.code == HubErrorCode.folderExists) {
        _takenNames.add(name.toLowerCase());
      } else if (error.code != HubErrorCode.sessionEnded) {
        _saveError = error;
      }
    });
  }

  Future<void> _delete() async {
    final folderName = widget.folderName;
    if (folderName == null ||
        !await confirmDeleteRoomFolder(context, folderName) ||
        !mounted) {
      return;
    }
    Navigator.of(context).pop();
    widget.onDelete();
  }

  List<RoomSummary> get _visibleCandidates {
    final query = _query.trim().toLowerCase();
    if (query.isEmpty) {
      return _candidates;
    }
    return _candidates
        .where((room) => room.name.toLowerCase().contains(query))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final rooms = _visibleCandidates;

    final saveError = _saveError;

    return Scaffold(
      appBar: AppBar(
        leading: const CloseButton(),
        title: Text(_isEditing ? l10n.roomFolderEdit : l10n.roomFolderNew),
        actions: [
          if (_isEditing)
            IconButton(
              tooltip: l10n.roomFolderDelete,
              icon: const Icon(Icons.delete_outline),
              onPressed: _isSaving ? null : _delete,
            ),
          Padding(
            padding: const EdgeInsetsDirectional.only(start: 4, end: 12),
            child: FilledButton(
              onPressed: _canSave(l10n) ? _save : null,
              child: Text(l10n.save),
            ),
          ),
        ],
        bottom: _isSaving
            ? const PreferredSize(
                preferredSize: Size.fromHeight(4),
                child: LinearProgressIndicator(),
              )
            : null,
      ),
      body: CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: TextField(
                controller: _nameController,
                autofocus: !_isEditing,
                textInputAction: TextInputAction.done,
                decoration: InputDecoration(
                  labelText: l10n.roomFolderNameLabel,
                  hintText: l10n.roomFolderNameHint,
                  errorText: _nameError(l10n),
                  prefixIcon: const Icon(Icons.folder_outlined),
                  border: const OutlineInputBorder(),
                ),
              ),
            ),
          ),
          if (saveError != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  hubErrorMessage(
                    l10n,
                    l10n.roomListFolderSaveFailed,
                    saveError,
                  ),
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ),
          SliverToBoxAdapter(
            child: _ChatsHeader(selectedCount: _selectedRoomIds.length),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
              child: SearchBar(
                hintText: l10n.roomSearchHint,
                leading: const Icon(Icons.search),
                onChanged: (query) => setState(() => _query = query),
              ),
            ),
          ),
          if (rooms.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Text(
                  l10n.roomListNoResults,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            )
          else
            SliverList.builder(
              itemCount: rooms.length,
              itemBuilder: (context, index) {
                final room = rooms[index];
                return CheckboxListTile(
                  key: ValueKey(room.id),
                  value: _selectedRoomIds.contains(room.id),
                  onChanged: (_) => _toggle(room.id),
                  secondary: Avatar(
                    name: room.name,
                    avatarUrl: room.avatarUrl,
                    roomId: room.id,
                  ),
                  title: Text(
                    room.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

/// Section header over the chat picker, with how many chats are picked or,
/// while none is, the reminder that a folder needs one.
class _ChatsHeader extends StatelessWidget {
  final int selectedCount;

  const _ChatsHeader({required this.selectedCount});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Row(
        children: [
          Text(
            l10n.roomFolderChats,
            style: theme.textTheme.titleSmall?.copyWith(
              color: colorScheme.primary,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              selectedCount == 0
                  ? l10n.roomFolderPickChatsHint
                  : l10n.roomFolderSelectedCount(selectedCount),
              textAlign: TextAlign.end,
              style: theme.textTheme.labelMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
