import 'dart:async';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_details.dart';
import 'package:meteor/services/avatar_image_picker.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/avatar_editor.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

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

class _EditRoomProfileDialogState extends State<EditRoomProfileDialog>
    with AccountScoped {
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
      (_hasNameChange || _hasTopicChange || _hasAvatarChange);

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
          await hub.setRoomName(roomId, name);
          _savedName = name;
        });
        // Signing out closes the dialog while a save is still waiting.
        if (!mounted) return;
      }
      if (_hasTopicChange) {
        final topic = _enteredTopic;
        await _attempt(l10n, l10n.roomProfileTopicSaveFailed, () async {
          await hub.setRoomTopic(roomId, topic.isEmpty ? null : topic);
          _savedTopic = topic;
        });
        if (!mounted) return;
      }
      final pickedAvatar = _pickedAvatar;
      if (_permissions.canEditAvatar && pickedAvatar != null) {
        await _attempt(l10n, l10n.roomProfileAvatarSaveFailed, () async {
          await hub.setRoomAvatar(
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
          await hub.removeRoomAvatar(roomId);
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
              // A direct chat shows the other person's avatar instead, so
              // that is not what this edits.
              Center(
                child: AvatarEditor(
                  avatar: Avatar(
                    roomId: widget.details.id,
                    name: widget.details.name,
                    avatarUrl: _isAvatarRemovalPending
                        ? null
                        : widget.details.roomAvatarUrl,
                    radius: 48,
                  ),
                  pickedBytes: _pickedAvatar?.bytes,
                  radius: 48,
                  label: l10n.roomProfileChangeAvatar,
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
              ),
              if (widget.details.isDirect)
                _AvatarHint(l10n.roomProfileDirectChatAvatarHint),
              if (!_permissions.canEditAvatar)
                _AvatarHint(l10n.roomProfileAvatarNotAllowed),
              const SizedBox(height: 16),
              FocusReturn(
                busy: _isSaving,
                child: TextField(
                  key: const ValueKey('room-profile-name'),
                  controller: _nameController,
                  enabled: _permissions.canEditName && !_isSaving,
                  textInputAction: TextInputAction.next,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    labelText: l10n.roomProfileName,
                    // Without a name of its own the room already shows the
                    // members' names, which is what an empty field keeps.
                    hintText: widget.details.explicitName == null
                        ? widget.details.name
                        : null,
                    helperText: _permissions.canEditName
                        ? l10n.roomProfileNameHelp
                        : l10n.roomProfileNameNotAllowed,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              FocusReturn(
                busy: _isSaving,
                child: TextField(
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
              ),
              MotionReveal(
                pace: RevealPace.strip,
                child: error == null
                    ? null
                    : Padding(
                        padding: const EdgeInsets.only(top: 16),
                        child: InlineError(error),
                      ),
              ),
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
