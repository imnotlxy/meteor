import 'dart:async';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/services/avatar_image_picker.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/avatar_editor.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/services/account_scope.dart';

/// Form for creating a space: name, optional topic and avatar, and whether
/// it is public (listed in the directory, with an address) or invite-only.
///
/// Pops with the created [SpaceRoom] so the caller can open it right away,
/// before sync has delivered the space.
class NewSpacePage extends StatefulWidget {
  const NewSpacePage({super.key});

  @override
  State<NewSpacePage> createState() => _NewSpacePageState();
}

class _NewSpacePageState extends State<NewSpacePage> with AccountScoped {
  static const double _avatarRadius = 56;

  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _topicController = TextEditingController();
  final TextEditingController _aliasController = TextEditingController();
  final _aliasFocusNode = FocusNode();

  /// Set by a submission whose address is taken, until the address changes.
  bool _isAliasTaken = false;
  late String? _serverName = account.accountInfo.profile?.serverName;
  final ImagePicker _avatarPicker = ImagePicker();
  PickedAvatar? _avatar;
  bool _isPublic = false;
  bool _isPickingAvatar = false;
  bool _isCreating = false;

  @override
  void initState() {
    super.initState();
    if (_serverName == null) {
      unawaited(_loadServerName());
    }
  }

  Future<void> _loadServerName() async {
    final profile = await account.accountInfo.loadCached();
    if (mounted && profile != null) {
      setState(() => _serverName = profile.serverName);
    }
  }

  /// Brings the address field and its error into view: the focus may
  /// already be on it, left there when the user scrolled on to the button
  /// on a screen too small for the whole form, and then nothing moves.
  void _revealAliasField() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final field = _aliasFocusNode.context;
      if (field != null && field.mounted) {
        unawaited(Scrollable.ensureVisible(field, alignment: 0.5));
      }
    });
  }

  @override
  void dispose() {
    _nameController.dispose();
    _topicController.dispose();
    _aliasController.dispose();
    _aliasFocusNode.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    setState(() => _isPickingAvatar = true);
    try {
      final avatar = await pickAvatarImage(context, _avatarPicker);
      if (mounted && avatar != null) {
        setState(() => _avatar = avatar);
      }
    } finally {
      if (mounted) {
        setState(() => _isPickingAvatar = false);
      }
    }
  }

  Future<void> _createSpace() async {
    final l10n = context.l10n;
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      showErrorSnackBar(
        context,
        l10n.newSpaceNameRequired,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    setState(() => _isCreating = true);
    final topic = _topicController.text.trimmedOrNull;
    try {
      final avatar = _avatar;
      final spaceId = await hub.createSpace(
        name: name,
        topic: topic,
        aliasLocalpart: _isPublic ? _aliasController.text.trimmedOrNull : null,
        isPublic: _isPublic,
        avatarContentType: avatar?.contentType,
        avatarBytes: avatar?.bytes,
      );
      if (!mounted) return;
      Navigator.of(context).pop(
        SpaceRoom(
          roomId: spaceId,
          name: name,
          topic: topic,
          isSpace: true,
          joinedMembersCount: 1,
          membership: SpaceRoomMembership.joined,
          joinRule: _isPublic ? SpaceJoinRule.public : SpaceJoinRule.invite,
        ),
      );
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (!mounted) return;
      final isAliasTaken = error.code == HubErrorCode.addressInUse;
      setState(() {
        _isCreating = false;
        _isAliasTaken = isAliasTaken;
      });
      if (isAliasTaken) {
        _aliasFocusNode.requestFocus();
        _revealAliasField();
        return;
      }
      if (error.code == HubErrorCode.sessionEnded) return;
      showHubErrorSnackBar(
        context,
        l10n.newSpaceCreateFailed,
        error,
        kind: ErrorVisibility.essential,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.newSpaceTitle)),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: ListenableBuilder(
                listenable: _nameController,
                builder: (context, _) => AvatarEditor(
                  avatar: _nameController.text.trim().isEmpty
                      ? const AvatarPlaceholder(
                          radius: _avatarRadius,
                          isSpace: true,
                        )
                      : Avatar(
                          name: _nameController.text.trim(),
                          radius: _avatarRadius,
                          isSpace: true,
                        ),
                  pickedBytes: _avatar?.bytes,
                  radius: _avatarRadius,
                  isSpace: true,
                  label: l10n.newSpaceChooseAvatar,
                  isPicking: _isPickingAvatar,
                  backgroundColor: colorScheme.surface,
                  onPick: _isCreating ? null : _pickAvatar,
                  onRemove: _avatar == null || _isCreating
                      ? null
                      : () => setState(() => _avatar = null),
                ),
              ),
            ),
            const SizedBox(height: 20),
            TextField(
              controller: _nameController,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(labelText: l10n.newSpaceName),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _topicController,
              minLines: 2,
              maxLines: 4,
              decoration: InputDecoration(
                labelText: l10n.newSpaceTopic,
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 20),
            Text(l10n.newSpaceVisibility, style: textTheme.titleSmall),
            const SizedBox(height: 8),
            SegmentedButton<bool>(
              segments: [
                ButtonSegment(
                  value: false,
                  icon: const Icon(Icons.lock_outline),
                  label: Text(l10n.newSpacePrivate),
                ),
                ButtonSegment(
                  value: true,
                  icon: const Icon(Icons.public),
                  label: Text(l10n.newSpacePublic),
                ),
              ],
              selected: {_isPublic},
              onSelectionChanged: _isCreating
                  ? null
                  : (selection) => setState(() => _isPublic = selection.first),
            ),
            const SizedBox(height: 8),
            Text(
              _isPublic
                  ? l10n.newSpacePublicDescription
                  : l10n.newSpacePrivateDescription,
              style: textTheme.bodySmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (_isPublic) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _aliasController,
                focusNode: _aliasFocusNode,
                onChanged: (_) {
                  if (_isAliasTaken) setState(() => _isAliasTaken = false);
                },
                decoration: InputDecoration(
                  labelText: l10n.newSpaceAddress,
                  hintText: l10n.newSpaceAddressHint,
                  prefixText: '#',
                  suffixText: _serverName == null ? null : ':$_serverName',
                  errorText: _isAliasTaken ? l10n.errorAddressInUse : null,
                ),
              ),
            ],
            const SizedBox(height: 24),
            FilledButton.icon(
              onPressed: _isCreating ? null : _createSpace,
              icon: _isCreating
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.add),
              label: Text(
                _isCreating ? l10n.newRoomCreating : l10n.newSpaceCreate,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
