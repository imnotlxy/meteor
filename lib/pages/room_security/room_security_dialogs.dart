/// Dialogs of the room security and privacy page: confirming encryption,
/// adding an address and choosing the spaces a restricted room lets in.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/services/account_scope.dart';

const _dialogWidth = 420.0;

/// Explains that encryption cannot be turned off again and what it changes
/// for bridges, bots and new members. Resolves to whether the user agreed.
Future<bool> confirmEnableEncryption(BuildContext context) async {
  final l10n = context.l10n;
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      icon: const Icon(Icons.lock_outline),
      title: Text(l10n.roomSecurityEncryptionConfirmTitle),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: _dialogWidth),
        child: Text(l10n.roomSecurityEncryptionConfirmBody),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.roomSecurityEncryptionConfirm),
        ),
      ],
    ),
  );
  return confirmed ?? false;
}

/// Asks for the local part of a new address on [serverName] and adds it.
/// The dialog stays open with the reason when the address is taken or
/// cannot be added. Resolves to the added address, or `null` when none was.
Future<AddedRoomAlias?> showAddRoomAddressDialog(
  BuildContext context, {
  required String roomId,
  required String serverName,
}) {
  return showDialog<AddedRoomAlias>(
    context: context,
    barrierDismissible: false,
    builder: (context) =>
        AddRoomAddressDialog(roomId: roomId, serverName: serverName),
  );
}

class AddRoomAddressDialog extends StatefulWidget {
  final String roomId;
  final String serverName;

  const AddRoomAddressDialog({
    super.key,
    required this.roomId,
    required this.serverName,
  });

  @override
  State<AddRoomAddressDialog> createState() => _AddRoomAddressDialogState();
}

class _AddRoomAddressDialogState extends State<AddRoomAddressDialog>
    with AccountScoped {
  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  bool _isSubmitting = false;
  String? _error;

  String get _localpart => _controller.text.trim();

  /// The homeserver decides what else it accepts; these would only make an
  /// address that cannot be typed or parsed.
  bool get _isWellFormed =>
      _localpart.isNotEmpty && !_localpart.contains(RegExp(r'[\s:#]'));

  @override
  void dispose() {
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_isSubmitting || !_isWellFormed) return;
    final l10n = context.l10n;
    setState(() {
      _isSubmitting = true;
      _error = null;
    });
    AddedRoomAlias? result;
    String? error;
    try {
      result = await hub.addRoomAlias(widget.roomId, _localpart);
      if (!result.added) error = l10n.roomSecurityAddressTaken;
    } on HubException catch (exception) {
      if (exception.code == HubErrorCode.sessionEnded) {
        if (mounted) Navigator.of(context).pop();
        return;
      }
      error = hubErrorMessage(
        l10n,
        l10n.roomSecurityAddAddressFailed,
        exception,
      );
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop(result);
      return;
    }
    setState(() {
      _isSubmitting = false;
      _error = error;
    });
    // Disabling the field while submitting took its focus away.
    _focusNode.requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final error = _error;
    final showsMalformed = _localpart.isNotEmpty && !_isWellFormed;

    return AlertDialog(
      title: Text(l10n.roomSecurityAddAddress),
      content: SizedBox(
        width: _dialogWidth,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              key: const ValueKey('room-address-localpart'),
              controller: _controller,
              focusNode: _focusNode,
              autofocus: true,
              enabled: !_isSubmitting,
              onChanged: (_) => setState(() => _error = null),
              onSubmitted: (_) => _submit(),
              decoration: InputDecoration(
                labelText: l10n.roomSecurityAddressLabel,
                prefixText: '#',
                suffixText: ':${widget.serverName}',
                errorText: showsMalformed
                    ? l10n.roomSecurityAddressMalformed
                    : null,
              ),
            ),
            MotionReveal(
              pace: RevealPace.strip,
              child: error == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: InlineError(error),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isSubmitting ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _isSubmitting || !_isWellFormed ? null : _submit,
          child: _isSubmitting
              ? const SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Text(l10n.roomSecurityAdd),
        ),
      ],
    );
  }
}

/// Lets the user pick the spaces whose members may join without an invite,
/// starting from [selected]. Spaces in [selected] the user is not in stay
/// listed by their ID. Resolves to the chosen IDs, or `null` when
/// cancelled.
Future<List<String>?> showSpaceChoiceDialog(
  BuildContext context, {
  required List<SpaceChoice> spaces,
  required List<String> selected,
}) {
  return showDialog<List<String>>(
    context: context,
    builder: (context) =>
        SpaceChoiceDialog(spaces: spaces, initiallySelected: selected),
  );
}

class SpaceChoiceDialog extends StatefulWidget {
  final List<SpaceChoice> spaces;
  final List<String> initiallySelected;

  const SpaceChoiceDialog({
    super.key,
    required this.spaces,
    required this.initiallySelected,
  });

  @override
  State<SpaceChoiceDialog> createState() => _SpaceChoiceDialogState();
}

class _SpaceChoiceDialogState extends State<SpaceChoiceDialog> {
  late final Set<String> _selected = {...widget.initiallySelected};

  late final List<SpaceChoice> _choices = [
    ...widget.spaces,
    for (final id in widget.initiallySelected)
      if (!widget.spaces.any((space) => space.roomId == id))
        SpaceChoice(roomId: id, name: id),
  ];

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return AlertDialog(
      title: Text(l10n.roomSecurityChooseSpaces),
      contentPadding: const EdgeInsets.symmetric(vertical: 16),
      content: SizedBox(
        width: _dialogWidth,
        child: _choices.isEmpty
            ? Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(l10n.roomSecurityNoSpaces),
              )
            : ListView(
                shrinkWrap: true,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                    child: Text(l10n.roomSecurityChooseSpacesHelp),
                  ),
                  for (final space in _choices)
                    CheckboxListTile(
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 24,
                      ),
                      value: _selected.contains(space.roomId),
                      title: Text(space.name),
                      onChanged: (checked) => setState(() {
                        if (checked ?? false) {
                          _selected.add(space.roomId);
                        } else {
                          _selected.remove(space.roomId);
                        }
                      }),
                    ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.of(context).pop([
                  for (final space in _choices)
                    if (_selected.contains(space.roomId)) space.roomId,
                ]),
          child: Text(l10n.save),
        ),
      ],
    );
  }
}
