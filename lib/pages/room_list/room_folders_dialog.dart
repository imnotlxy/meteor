import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_folders.dart';

/// Asks which custom folders [room] goes in, offering every one of [folders]
/// and a field to start a new one. Resolves to the chosen folder names, or
/// null when cancelled.
Future<List<String>?> showRoomFoldersDialog(
  BuildContext context, {
  required RoomSummary room,
  required List<String> folders,
}) {
  return showDialog<List<String>>(
    context: context,
    builder: (context) => _RoomFoldersDialog(room: room, folders: folders),
  );
}

class _RoomFoldersDialog extends StatefulWidget {
  final RoomSummary room;
  final List<String> folders;

  const _RoomFoldersDialog({required this.room, required this.folders});

  @override
  State<_RoomFoldersDialog> createState() => _RoomFoldersDialogState();
}

class _RoomFoldersDialogState extends State<_RoomFoldersDialog> {
  late final List<String> _folders = {
    ...widget.folders,
    ...widget.room.folders,
  }.toList()..sort(compareRoomFolderNames);
  late final Set<String> _selected = widget.room.folders.toSet();
  final TextEditingController _newFolderController = TextEditingController();
  late bool _isNamingNewFolder = _folders.isEmpty;
  String? _newFolderError;

  @override
  void dispose() {
    _newFolderController.dispose();
    super.dispose();
  }

  void _toggle(String folder, bool isSelected) {
    setState(() {
      if (isSelected) {
        _selected.add(folder);
      } else {
        _selected.remove(folder);
      }
    });
  }

  /// A name matching a folder that exists already, ignoring case, picks that
  /// folder instead of making a second one only told apart by case.
  void _addNewFolder() {
    final name = _newFolderController.text.trim();
    if (name.isEmpty) {
      return;
    }
    if (isRoomFolderNameTooLong(name)) {
      setState(() => _newFolderError = context.l10n.roomFolderNameTooLong);
      return;
    }
    final existing = _folders
        .where((folder) => folder.toLowerCase() == name.toLowerCase())
        .firstOrNull;
    setState(() {
      if (existing == null) {
        _folders
          ..add(name)
          ..sort(compareRoomFolderNames);
      }
      _selected.add(existing ?? name);
      _newFolderController.clear();
      _newFolderError = null;
      _isNamingNewFolder = false;
    });
  }

  void _save() {
    if (_newFolderController.text.trim().isNotEmpty) {
      _addNewFolder();
      if (_newFolderError != null) {
        return;
      }
    }
    Navigator.of(context).pop(_selected.toList()..sort(compareRoomFolderNames));
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);

    return AlertDialog(
      icon: const Icon(Icons.folder_outlined),
      title: Text(l10n.roomFoldersTitle),
      contentPadding: const EdgeInsets.only(top: 16, bottom: 8),
      content: SizedBox(
        width: 400,
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Text(
                _folders.isEmpty
                    ? l10n.roomFoldersIntro
                    : l10n.roomFoldersMessage(widget.room.name),
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            const SizedBox(height: 8),
            for (final folder in _folders)
              CheckboxListTile(
                key: ValueKey(folder),
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                secondary: const Icon(Icons.folder_outlined),
                title: Text(
                  folder,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                value: _selected.contains(folder),
                onChanged: (isSelected) => _toggle(folder, isSelected == true),
              ),
            if (_isNamingNewFolder)
              _NewFolderField(
                controller: _newFolderController,
                errorText: _newFolderError,
                onSubmitted: _addNewFolder,
              )
            else
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 24),
                leading: const Icon(Icons.create_new_folder_outlined),
                title: Text(l10n.roomFolderNew),
                onTap: () => setState(() => _isNamingNewFolder = true),
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(onPressed: _save, child: Text(l10n.save)),
      ],
    );
  }
}

class _NewFolderField extends StatelessWidget {
  final TextEditingController controller;
  final String? errorText;
  final VoidCallback onSubmitted;

  const _NewFolderField({
    required this.controller,
    required this.errorText,
    required this.onSubmitted,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Padding(
      padding: const EdgeInsets.fromLTRB(24, 8, 24, 8),
      child: TextField(
        controller: controller,
        autofocus: true,
        textInputAction: TextInputAction.done,
        decoration: InputDecoration(
          labelText: l10n.roomFolderNew,
          hintText: l10n.roomFolderNameHint,
          errorText: errorText,
          prefixIcon: const Icon(Icons.create_new_folder_outlined),
          suffixIcon: ListenableBuilder(
            listenable: controller,
            builder: (context, _) => IconButton(
              tooltip: l10n.roomFolderAdd,
              icon: const Icon(Icons.check),
              onPressed: controller.text.trim().isEmpty ? null : onSubmitted,
            ),
          ),
          border: const OutlineInputBorder(),
        ),
        onSubmitted: (_) => onSubmitted(),
      ),
    );
  }
}
