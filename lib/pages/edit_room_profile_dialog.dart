import 'dart:async';
import 'dart:typed_data';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/services/avatar_image_picker.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';

/// Opens the room profile editor. Resolves to whether every change was saved;
/// a cancelled or partly failed edit resolves to `false`.
Future<bool> showEditRoomProfileDialog(
  BuildContext context,
  RoomDetails details,
) async {
  final saved = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (context) => EditRoomProfileDialog(details: details),
  );
  return saved ?? false;
}

/// Edits a room's name, topic and avatar, each only when the user's power
/// level allows it. Nothing is written until Save; a failed save keeps every
/// edit and explains the failure in place so it can be retried.
class EditRoomProfileDialog extends StatefulWidget {
  final RoomDetails details;

  const EditRoomProfileDialog({super.key, required this.details});

  @override
  State<EditRoomProfileDialog> createState() => _EditRoomProfileDialogState();
}

class _EditRoomProfileDialogState extends State<EditRoomProfileDialog> {
  final ImagePicker _avatarPicker = ImagePicker();
  late final TextEditingController _nameController = TextEditingController(
    text: _savedName,
  );
  late final TextEditingController _topicController = TextEditingController(
    text: _savedTopic,
  );

  // What the room holds, as far as this dialog knows: a retry after a partial
  // failure only sends what has not been saved yet.
  late String _savedName = widget.details.explicitName ?? '';
  late String _savedTopic = widget.details.topic ?? '';
  late bool _hasSavedAvatar = widget.details.hasRoomAvatar;

  PickedAvatar? _pickedAvatar;
  bool _isAvatarRemovalPending = false;
  bool _isPickingAvatar = false;
  bool _isSaving = false;
  String? _error;

  RoomProfilePermissions get _permissions => widget.details.profilePermissions;

  String get _enteredName => _nameController.text.trim();
  String get _enteredTopic => _topicController.text.trim();

  bool get _hasNameChange =>
      _permissions.canEditName && _enteredName != _savedName.trim();
  bool get _hasTopicChange =>
      _permissions.canEditTopic && _enteredTopic != _savedTopic.trim();
  bool get _hasAvatarChange =>
      _permissions.canEditAvatar &&
      (_pickedAvatar != null || _isAvatarRemovalPending);

  bool get _canSave =>
      !_isSaving &&
      !_isPickingAvatar &&
      (_hasNameChange || _hasTopicChange || _hasAvatarChange) &&
      (!_hasNameChange || _enteredName.isNotEmpty);

  @override
  void dispose() {
    _nameController.dispose();
    _topicController.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    setState(() {
      _isPickingAvatar = true;
      _error = null;
    });
    String? rejection;
    final avatar = await pickAvatarImage(
      context,
      _avatarPicker,
      onRejected: (message) => rejection = message,
    );
    if (!mounted) return;
    setState(() {
      _isPickingAvatar = false;
      _error = rejection;
      if (avatar != null) {
        _pickedAvatar = avatar;
        _isAvatarRemovalPending = false;
      }
    });
  }

  void _removeAvatar() {
    setState(() {
      _pickedAvatar = null;
      _isAvatarRemovalPending = _hasSavedAvatar;
      _error = null;
    });
  }

  Future<void> _save() async {
    if (!_canSave) return;
    final l10n = context.l10n;
    setState(() {
      _isSaving = true;
      _error = null;
    });
    final roomId = widget.details.id;
    try {
      if (_hasNameChange) {
        final name = _enteredName;
        await _attempt(l10n, l10n.roomProfileNameSaveFailed, () async {
          await Hub.setRoomName(roomId, name);
          _savedName = name;
        });
        // Signing out closes the dialog while a save is still waiting.
        if (!mounted) return;
      }
      if (_hasTopicChange) {
        final topic = _enteredTopic;
        await _attempt(l10n, l10n.roomProfileTopicSaveFailed, () async {
          await Hub.setRoomTopic(roomId, topic.isEmpty ? null : topic);
          _savedTopic = topic;
        });
        if (!mounted) return;
      }
      final pickedAvatar = _pickedAvatar;
      if (_permissions.canEditAvatar && pickedAvatar != null) {
        await _attempt(l10n, l10n.roomProfileAvatarSaveFailed, () async {
          await Hub.setRoomAvatar(
            roomId,
            contentType: pickedAvatar.contentType,
            bytes: pickedAvatar.bytes,
          );
          _pickedAvatar = null;
          _hasSavedAvatar = true;
        });
        if (!mounted) return;
      } else if (_hasAvatarChange && _isAvatarRemovalPending) {
        await _attempt(l10n, l10n.roomProfileAvatarRemoveFailed, () async {
          await Hub.removeRoomAvatar(roomId);
          _isAvatarRemovalPending = false;
          _hasSavedAvatar = false;
        });
        if (!mounted) return;
      }
    } on _SessionEnded {
      // The app is already leaving the room for the login page.
      if (mounted) Navigator.of(context).pop(false);
      return;
    } on _SaveFailed catch (failure) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _error = failure.message;
      });
      return;
    }
    Navigator.of(context).pop(true);
  }

  Future<void> _attempt(
    AppLocalizations l10n,
    String action,
    Future<void> Function() save,
  ) async {
    try {
      await save();
    } on HubException catch (error) {
      if (error.code == HubErrorCode.sessionEnded) throw const _SessionEnded();
      throw _SaveFailed(_saveFailureMessage(l10n, action, error));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final error = _error;

    return PopScope(
      canPop: !_isSaving,
      child: AlertDialog(
        title: Text(l10n.roomProfileEditTitle),
        scrollable: true,
        content: SizedBox(
          width: 420,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _RoomAvatarEditor(
                details: widget.details,
                pickedAvatarBytes: _pickedAvatar?.bytes,
                isRemovalPending: _isAvatarRemovalPending,
                isPicking: _isPickingAvatar,
                canEdit: _permissions.canEditAvatar,
                onPick: _permissions.canEditAvatar && !_isSaving
                    ? () => unawaited(_pickAvatar())
                    : null,
                onRemove:
                    _permissions.canEditAvatar &&
                        !_isSaving &&
                        (_pickedAvatar != null ||
                            (_hasSavedAvatar && !_isAvatarRemovalPending))
                    ? _removeAvatar
                    : null,
              ),
              if (widget.details.isDirect)
                _AvatarHint(l10n.roomProfileDirectChatAvatarHint),
              if (!_permissions.canEditAvatar)
                _AvatarHint(l10n.roomProfileAvatarNotAllowed),
              const SizedBox(height: 16),
              TextField(
                key: const ValueKey('room-profile-name'),
                controller: _nameController,
                enabled: _permissions.canEditName && !_isSaving,
                textInputAction: TextInputAction.next,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: l10n.roomProfileName,
                  hintText: widget.details.name,
                  helperText: _permissions.canEditName
                      ? null
                      : l10n.roomProfileNameNotAllowed,
                  errorText: _hasNameChange && _enteredName.isEmpty
                      ? l10n.roomProfileNameRequired
                      : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('room-profile-topic'),
                controller: _topicController,
                enabled: _permissions.canEditTopic && !_isSaving,
                minLines: 2,
                maxLines: 5,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: l10n.roomProfileTopic,
                  helperText: _permissions.canEditTopic
                      ? l10n.roomProfileTopicHelp
                      : l10n.roomProfileTopicNotAllowed,
                ),
              ),
              if (error != null) _SaveError(error),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _isSaving
                ? null
                : () => Navigator.of(context).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _canSave ? () => unawaited(_save()) : null,
            child: _isSaving
                ? Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      ),
                      const SizedBox(width: 10),
                      Text(l10n.roomProfileSaving),
                    ],
                  )
                : Text(error == null ? l10n.save : l10n.retry),
          ),
        ],
      ),
    );
  }
}

class _SessionEnded implements Exception {
  const _SessionEnded();
}

class _SaveFailed implements Exception {
  final String message;

  const _SaveFailed(this.message);
}

String _saveFailureMessage(
  AppLocalizations l10n,
  String action,
  HubException error,
) {
  if (error.code == HubErrorCode.forbidden) {
    return l10n.roomProfileSaveForbidden(action);
  }
  return hubErrorMessage(l10n, action, error);
}

/// The room's own avatar as it will be after saving, with a corner button to
/// choose a new one or remove it. A direct chat shows the other person's
/// avatar instead, so it is not what this edits.
class _RoomAvatarEditor extends StatelessWidget {
  final RoomDetails details;
  final Uint8List? pickedAvatarBytes;
  final bool isRemovalPending;
  final bool isPicking;
  final bool canEdit;
  final VoidCallback? onPick;
  final VoidCallback? onRemove;

  const _RoomAvatarEditor({
    required this.details,
    required this.pickedAvatarBytes,
    required this.isRemovalPending,
    required this.isPicking,
    required this.canEdit,
    required this.onPick,
    required this.onRemove,
  });

  static const double _radius = 48;

  Future<void> _chooseAction(
    BuildContext context,
    MenuController menu,
    VoidCallback onPick,
  ) async {
    final onRemove = this.onRemove;
    if (onRemove == null) {
      onPick();
      return;
    }
    if (isDesktopPlatform(Theme.of(context).platform)) {
      menu.isOpen ? menu.close() : menu.open();
      return;
    }
    final action = await showModalBottomSheet<_AvatarAction>(
      context: context,
      showDragHandle: true,
      builder: (context) => const _AvatarActionsSheet(),
    );
    switch (action) {
      case _AvatarAction.pick:
        onPick();
      case _AvatarAction.remove:
        onRemove();
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final pickedAvatarBytes = this.pickedAvatarBytes;
    final onPick = this.onPick;

    return Center(
      child: MenuAnchor(
        menuChildren: [
          MenuItemButton(
            leadingIcon: const Icon(Icons.photo_library_outlined),
            onPressed: onPick,
            child: Text(l10n.roomProfileChooseImage),
          ),
          MenuItemButton(
            leadingIcon: const Icon(Icons.delete_outline),
            onPressed: onRemove,
            child: Text(l10n.roomProfileRemoveAvatar),
          ),
        ],
        builder: (context, menu, child) {
          final onTap = onPick != null && !isPicking
              ? () => unawaited(_chooseAction(context, menu, onPick))
              : null;
          return Semantics(
            button: canEdit,
            enabled: onTap != null,
            label: l10n.roomProfileChangeAvatar,
            onTap: onTap,
            excludeSemantics: true,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                InkWell(
                  customBorder: const CircleBorder(),
                  onTap: onTap,
                  child: pickedAvatarBytes != null
                      ? ClipOval(
                          child: Image.memory(
                            pickedAvatarBytes,
                            width: _radius * 2,
                            height: _radius * 2,
                            fit: BoxFit.cover,
                          ),
                        )
                      : Avatar(
                          roomId: details.id,
                          name: details.name,
                          avatarUrl: isRemovalPending
                              ? null
                              : details.roomAvatarUrl,
                          radius: _radius,
                        ),
                ),
                if (canEdit)
                  PositionedDirectional(
                    end: -6,
                    bottom: -6,
                    child: _AvatarEditBadge(isPicking: isPicking, onTap: onTap),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Sits on the avatar's corner, ringed in the dialog's own surface colour so
/// it reads as separate from the image beneath it.
class _AvatarEditBadge extends StatelessWidget {
  final bool isPicking;
  final VoidCallback? onTap;

  const _AvatarEditBadge({required this.isPicking, required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const size = 36.0;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        shape: BoxShape.circle,
      ),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: isPicking
            ? DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.secondaryContainer,
                  shape: BoxShape.circle,
                ),
                child: SizedBox.square(
                  dimension: size,
                  child: Padding(
                    padding: const EdgeInsets.all(9),
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              )
            : IconButton.filledTonal(
                tooltip: context.l10n.roomProfileChangeAvatar,
                onPressed: onTap,
                iconSize: 18,
                constraints: const BoxConstraints.tightFor(
                  width: size,
                  height: size,
                ),
                padding: EdgeInsets.zero,
                icon: const Icon(Icons.photo_camera_outlined),
              ),
      ),
    );
  }
}

enum _AvatarAction { pick, remove }

class _AvatarActionsSheet extends StatelessWidget {
  const _AvatarActionsSheet();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.photo_library_outlined),
              title: Text(l10n.roomProfileChooseImage),
              onTap: () => Navigator.of(context).pop(_AvatarAction.pick),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.delete_outline),
              title: Text(l10n.roomProfileRemoveAvatar),
              onTap: () => Navigator.of(context).pop(_AvatarAction.remove),
            ),
          ],
        ),
      ),
    );
  }
}

class _AvatarHint extends StatelessWidget {
  final String message;

  const _AvatarHint(this.message);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Text(
        message,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _SaveError extends StatelessWidget {
  final String message;

  const _SaveError(this.message);

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, size: 20, color: colorScheme.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              message,
              style: Theme.of(context).textTheme.bodyMedium
                  ?.copyWith(color: colorScheme.error),
            ),
          ),
        ],
      ),
    );
  }
}
