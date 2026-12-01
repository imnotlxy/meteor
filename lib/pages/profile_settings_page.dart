import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:image_picker/image_picker.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/services/avatar_image_picker.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/avatar_editor.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Lets the signed-in user update their Matrix profile name and avatar.
class ProfileSettingsPage extends StatefulWidget {
  const ProfileSettingsPage({super.key, this.initialProfile});

  final AccountProfile? initialProfile;

  @override
  State<ProfileSettingsPage> createState() => _ProfileSettingsPageState();
}

class _ProfileSettingsPageState extends State<ProfileSettingsPage>
    with AccountScoped {
  final ImagePicker _avatarPicker = ImagePicker();
  late final TextEditingController _displayNameController;
  AccountProfile? _profile;
  Uint8List? _selectedAvatarBytes;
  String? _selectedAvatarContentType;
  bool _isAvatarRemovalPending = false;
  bool _isLoading = true;
  bool _isSaving = false;
  bool _isPickingAvatar = false;
  String? _avatarError;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    _profile = widget.initialProfile;
    _isLoading = widget.initialProfile == null;
    _displayNameController = TextEditingController(
      text: widget.initialProfile?.displayName ?? '',
    );
    _displayNameController.addListener(_handleDisplayNameChanged);
    unawaited(_loadAccountInfo());
  }

  @override
  void dispose() {
    _displayNameController
      ..removeListener(_handleDisplayNameChanged)
      ..dispose();
    super.dispose();
  }

  bool get _hasAvatarChange =>
      _selectedAvatarBytes != null || _isAvatarRemovalPending;

  bool get _canRemoveAvatar =>
      _selectedAvatarBytes != null ||
      (_profile?.avatarUrl != null && !_isAvatarRemovalPending);

  bool get _hasDisplayNameChange {
    final displayName = _displayNameController.text.trim();
    final currentDisplayName = _profile?.displayName.trim();
    return displayName.isNotEmpty && displayName != currentDisplayName;
  }

  bool get _canSave {
    return !_isSaving &&
        _displayNameController.text.trim().isNotEmpty &&
        (_hasDisplayNameChange || _hasAvatarChange);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final pageWidth = MediaQuery.sizeOf(context).width;
    final horizontalPadding = pageWidth >= 720 ? 32.0 : 20.0;
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.profileTitle)),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                12,
                horizontalPadding,
                28,
              ),
              children: [
                _ProfileHeroCard(
                  profile: _profile,
                  selectedAvatarBytes: _selectedAvatarBytes,
                  isAvatarRemovalPending: _isAvatarRemovalPending,
                  isLoading: _isLoading,
                  isPickingAvatar: _isPickingAvatar,
                  avatarError: _avatarError,
                  onPickAvatar: _isSaving ? null : _pickAvatarFromGallery,
                  onRemoveAvatar: _canRemoveAvatar && !_isSaving
                      ? _removeAvatar
                      : null,
                ),
                const SizedBox(height: 24),
                FocusReturn(
                  busy: _isSaving,
                  child: TextField(
                    controller: _displayNameController,
                    enabled: !_isSaving,
                    textInputAction: TextInputAction.done,
                    textCapitalization: TextCapitalization.words,
                    decoration: InputDecoration(
                      labelText: l10n.profileDisplayName,
                      hintText: l10n.profileDisplayNameHint,
                      prefixIcon: const Icon(Icons.badge_outlined),
                      filled: true,
                      fillColor: colorScheme.surfaceContainerHighest,
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(20),
                        borderSide: BorderSide.none,
                      ),
                    ),
                    onSubmitted: (_) => _saveProfile(),
                  ),
                ),
                const SizedBox(height: 12),
                _ProfileTipCard(
                  icon: Icons.auto_awesome_outlined,
                  title: l10n.profileTipTitle,
                  body: l10n.profileTipBody,
                ),
                if (_saveError case final saveError?) ...[
                  const SizedBox(height: 16),
                  InlineError(saveError),
                ],
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _canSave ? _saveProfile : null,
                  icon: _isSaving
                      ? SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onSurfaceVariant,
                          ),
                        )
                      : const Icon(Icons.check_rounded),
                  label: Text(
                    _isSaving ? l10n.profileSaving : l10n.profileSaveChanges,
                  ),
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(52),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _handleDisplayNameChanged() {
    setState(() {});
  }

  Future<void> _loadAccountInfo() async {
    if (_profile == null) {
      final cachedProfile = await account.accountInfo.loadCached();
      if (!mounted) {
        return;
      }
      if (cachedProfile != null && _profile == null) {
        _applyProfile(cachedProfile);
      }
    }

    final AccountProfile? profile;
    try {
      profile = await account.accountInfo.fetch();
    } on HubException {
      return;
    }
    if (!mounted || profile == null) {
      return;
    }
    _applyProfile(profile);
  }

  void _applyProfile(AccountProfile profile) {
    final shouldUseServerDisplayName =
        !_hasDisplayNameChange && !_hasAvatarChange && !_isSaving;
    setState(() {
      _isLoading = false;
      _profile = profile;
      if (shouldUseServerDisplayName) {
        _displayNameController.text = profile.displayName;
      }
    });
  }

  Future<void> _pickAvatarFromGallery() async {
    if (_isSaving || _isPickingAvatar) {
      return;
    }

    setState(() {
      _isPickingAvatar = true;
      _avatarError = null;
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
      _avatarError = rejection;
      if (avatar != null) {
        _selectedAvatarBytes = avatar.bytes;
        _selectedAvatarContentType = avatar.contentType;
        _isAvatarRemovalPending = false;
      }
    });
  }

  void _removeAvatar() {
    setState(() {
      _selectedAvatarBytes = null;
      _selectedAvatarContentType = null;
      _isAvatarRemovalPending = _profile?.avatarUrl != null;
      _avatarError = null;
    });
  }

  Future<void> _saveProfile() async {
    if (!_canSave) {
      return;
    }

    final displayName = _displayNameController.text.trim();
    final l10n = context.l10n;
    setState(() {
      _isSaving = true;
      _saveError = null;
    });

    final selectedAvatarBytes = _selectedAvatarBytes;
    final AvatarChange avatar = switch ((
      selectedAvatarBytes,
      _isAvatarRemovalPending,
    )) {
      (final bytes?, _) => ReplaceAvatar(
        bytes,
        contentType: _selectedAvatarContentType,
      ),
      (null, true) => const RemoveAvatar(),
      (null, false) => const KeepAvatar(),
    };
    final AccountProfile updatedProfile;
    try {
      updatedProfile = await account.accountInfo.update(
        displayName: _hasDisplayNameChange ? displayName : null,
        avatar: avatar,
      );
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _saveError = hubErrorMessage(l10n, l10n.profileUpdateFailed, error);
      });
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(updatedProfile);
  }
}

class _ProfileHeroCard extends StatelessWidget {
  const _ProfileHeroCard({
    required this.profile,
    required this.selectedAvatarBytes,
    required this.isAvatarRemovalPending,
    required this.isLoading,
    required this.isPickingAvatar,
    required this.avatarError,
    required this.onPickAvatar,
    required this.onRemoveAvatar,
  });

  final AccountProfile? profile;
  final Uint8List? selectedAvatarBytes;
  final bool isAvatarRemovalPending;
  final bool isLoading;
  final bool isPickingAvatar;
  final String? avatarError;
  final VoidCallback? onPickAvatar;
  final VoidCallback? onRemoveAvatar;

  static const double _avatarRadius = 54;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final profile = this.profile;
    final avatarError = this.avatarError;
    final l10n = context.l10n;
    final displayName =
        profile?.displayName ??
        (isLoading ? l10n.profileLoading : l10n.profileUnknownUser);
    final matrixId = profile?.matrixId ?? l10n.profileMatrixProfile;

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(32),
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            colorScheme.primaryContainer,
            colorScheme.secondaryContainer,
            colorScheme.tertiaryContainer,
          ],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            // Sets the avatar off from the gradient, whose colours an
            // avatar without an image shares.
            DecoratedBox(
              decoration: BoxDecoration(
                color: colorScheme.surface.withValues(alpha: 0.62),
                shape: BoxShape.circle,
                border: Border.all(
                  color: colorScheme.onPrimaryContainer.withValues(alpha: 0.16),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: AvatarEditor(
                  avatar: profile == null
                      ? const AvatarPlaceholder(radius: _avatarRadius)
                      : Avatar(
                          name: profile.displayName,
                          avatarUrl: isAvatarRemovalPending
                              ? null
                              : profile.avatarUrl,
                          radius: _avatarRadius,
                        ),
                  pickedBytes: selectedAvatarBytes,
                  radius: _avatarRadius,
                  label: l10n.profileChangeAvatarSemanticLabel,
                  isPicking: isPickingAvatar,
                  backgroundColor: colorScheme.surface,
                  onPick: onPickAvatar,
                  onRemove: onRemoveAvatar,
                ),
              ),
            ),
            if (avatarError != null) ...[
              const SizedBox(height: 14),
              InlineError(avatarError),
            ],
            const SizedBox(height: 18),
            Text(
              displayName,
              textAlign: TextAlign.center,
              style: textTheme.headlineSmall?.copyWith(
                fontWeight: FontWeight.w800,
                color: colorScheme.onPrimaryContainer,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              matrixId,
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onPrimaryContainer.withValues(alpha: 0.72),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProfileTipCard extends StatelessWidget {
  const _ProfileTipCard({
    required this.icon,
    required this.title,
    required this.body,
  });

  final IconData icon;
  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: colorScheme.primaryContainer,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Padding(
                padding: const EdgeInsets.all(10),
                child: Icon(icon, color: colorScheme.onPrimaryContainer),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium
                        ?.copyWith(fontWeight: FontWeight.w700),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    body,
                    style: Theme.of(context).textTheme.bodyMedium
                        ?.copyWith(color: colorScheme.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
