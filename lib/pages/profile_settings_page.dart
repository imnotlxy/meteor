import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:image_picker/image_picker.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Lets the signed-in user update their Matrix profile name and avatar.
class ProfileSettingsPage extends StatefulWidget {
  const ProfileSettingsPage({super.key, this.initialProfile});

  final AccountProfile? initialProfile;

  @override
  State<ProfileSettingsPage> createState() => _ProfileSettingsPageState();
}

class _ProfileSettingsPageState extends State<ProfileSettingsPage> {
  static const int _maxAvatarBytes = 10 * 1024 * 1024;

  final ImagePicker _avatarPicker = ImagePicker();
  late final TextEditingController _displayNameController;
  AccountProfile? _profile;
  Uint8List? _selectedAvatarBytes;
  String? _selectedAvatarContentType;
  bool _isAvatarRemovalPending = false;
  bool _isLoading = true;
  bool _isSaving = false;
  bool _isPickingAvatar = false;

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
                  onAvatarTap: _pickAvatarFromGallery,
                  onRemoveAvatar: _canRemoveAvatar && !_isSaving
                      ? _removeAvatar
                      : null,
                ),
                const SizedBox(height: 24),
                TextField(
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
                const SizedBox(height: 12),
                _ProfileTipCard(
                  icon: Icons.auto_awesome_outlined,
                  title: l10n.profileTipTitle,
                  body: l10n.profileTipBody,
                ),
                const SizedBox(height: 24),
                FilledButton.icon(
                  onPressed: _canSave ? _saveProfile : null,
                  icon: _isSaving
                      ? SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onPrimary,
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
      final cachedProfile = await AccountInfoStore.instance.loadCached();
      if (!mounted) {
        return;
      }
      if (cachedProfile != null && _profile == null) {
        _applyProfile(cachedProfile);
      }
    }

    final AccountProfile? profile;
    try {
      profile = await AccountInfoStore.instance.fetch();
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

    final l10n = context.l10n;
    setState(() {
      _isPickingAvatar = true;
    });

    try {
      final image = await _avatarPicker.pickImage(
        source: ImageSource.gallery,
        requestFullMetadata: false,
      );
      if (!mounted || image == null) {
        return;
      }

      final imageSize = await image.length();
      if (imageSize > _maxAvatarBytes) {
        _showValidationError(l10n.profileImageTooLarge);
        return;
      }

      final bytes = await image.readAsBytes();
      if (bytes.isEmpty) {
        _showValidationError(l10n.profileImageUnreadable);
        return;
      }
      if (bytes.length > _maxAvatarBytes) {
        _showValidationError(l10n.profileImageTooLarge);
        return;
      }

      final contentType = _contentTypeForImage(image, bytes);
      if (contentType == null) {
        _showValidationError(l10n.profileImageUnsupported);
        return;
      }

      setState(() {
        _selectedAvatarBytes = bytes;
        _selectedAvatarContentType = contentType;
        _isAvatarRemovalPending = false;
      });
      _showSnackBar(l10n.profileAvatarSelectedHint);
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        l10n.profileImagePickerFailed,
        details: '$error',
        kind: ErrorVisibility.essential,
      );
    } finally {
      if (mounted) {
        setState(() {
          _isPickingAvatar = false;
        });
      }
    }
  }

  void _removeAvatar() {
    final hasServerAvatar = _profile?.avatarUrl != null;
    setState(() {
      _selectedAvatarBytes = null;
      _selectedAvatarContentType = null;
      _isAvatarRemovalPending = hasServerAvatar;
    });
    if (hasServerAvatar) {
      _showSnackBar(context.l10n.profileAvatarRemovalHint);
    }
  }

  Future<void> _saveProfile() async {
    if (!_canSave) {
      return;
    }

    final displayName = _displayNameController.text.trim();
    setState(() {
      _isSaving = true;
    });

    final AccountProfile updatedProfile;
    try {
      updatedProfile = await AccountInfoStore.instance.update(
        displayName: _hasDisplayNameChange ? displayName : null,
        updateAvatar: _selectedAvatarBytes != null,
        removeAvatar: _isAvatarRemovalPending,
        avatarContentType: _selectedAvatarContentType,
        avatarBytes: _selectedAvatarBytes,
      );
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
      });
      showHubErrorSnackBar(
        context,
        context.l10n.profileUpdateFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (!mounted) return;
    Navigator.of(context).pop(updatedProfile);
  }

  String? _contentTypeForImage(XFile image, Uint8List bytes) {
    final mimeType = image.mimeType?.toLowerCase();
    if (mimeType == 'image/jpeg') {
      return 'image/jpeg';
    }
    if (mimeType == 'image/png') {
      return 'image/png';
    }
    if (mimeType == 'image/gif') {
      return 'image/gif';
    }
    if (mimeType == 'image/webp') {
      return 'image/webp';
    }

    final fileName = image.name.toLowerCase();
    if (fileName.endsWith('.jpg') || fileName.endsWith('.jpeg')) {
      return 'image/jpeg';
    }
    if (fileName.endsWith('.png')) {
      return 'image/png';
    }
    if (fileName.endsWith('.gif')) {
      return 'image/gif';
    }
    if (fileName.endsWith('.webp')) {
      return 'image/webp';
    }

    if (_hasJpegSignature(bytes)) {
      return 'image/jpeg';
    }
    if (_hasPngSignature(bytes)) {
      return 'image/png';
    }
    if (_hasGifSignature(bytes)) {
      return 'image/gif';
    }
    if (_hasWebpSignature(bytes)) {
      return 'image/webp';
    }
    return null;
  }

  bool _hasJpegSignature(Uint8List bytes) {
    return bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF;
  }

  bool _hasPngSignature(Uint8List bytes) {
    return bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A;
  }

  bool _hasGifSignature(Uint8List bytes) {
    return bytes.length >= 6 &&
        bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38 &&
        (bytes[4] == 0x37 || bytes[4] == 0x39) &&
        bytes[5] == 0x61;
  }

  bool _hasWebpSignature(Uint8List bytes) {
    return bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50;
  }

  void _showValidationError(String message) {
    showErrorSnackBar(context, message, kind: ErrorVisibility.essential);
  }

  void _showSnackBar(String message) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }
}

class _ProfileHeroCard extends StatelessWidget {
  const _ProfileHeroCard({
    required this.profile,
    required this.selectedAvatarBytes,
    required this.isAvatarRemovalPending,
    required this.isLoading,
    required this.isPickingAvatar,
    required this.onAvatarTap,
    required this.onRemoveAvatar,
  });

  final AccountProfile? profile;
  final Uint8List? selectedAvatarBytes;
  final bool isAvatarRemovalPending;
  final bool isLoading;
  final bool isPickingAvatar;
  final VoidCallback onAvatarTap;
  final VoidCallback? onRemoveAvatar;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final profile = this.profile;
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
            _EditableAvatar(
              name: profile?.displayName,
              avatarUrl: isAvatarRemovalPending ? null : profile?.avatarUrl,
              selectedAvatarBytes: selectedAvatarBytes,
              isPickingAvatar: isPickingAvatar,
              onTap: onAvatarTap,
            ),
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
            const SizedBox(height: 18),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton.icon(
                  onPressed: isPickingAvatar ? null : onAvatarTap,
                  icon: isPickingAvatar
                      ? SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onPrimaryContainer,
                          ),
                        )
                      : const Icon(Icons.add_photo_alternate_outlined),
                  label: Text(
                    isPickingAvatar
                        ? l10n.profileOpeningPicker
                        : selectedAvatarBytes == null
                        ? l10n.profileChangeAvatar
                        : l10n.profileAvatarSelected,
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: colorScheme.onPrimaryContainer,
                    side: BorderSide(
                      color: colorScheme.onPrimaryContainer.withValues(
                        alpha: 0.36,
                      ),
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(18),
                    ),
                  ),
                ),
                if (onRemoveAvatar != null)
                  TextButton.icon(
                    onPressed: onRemoveAvatar,
                    icon: const Icon(Icons.delete_outline),
                    label: Text(l10n.profileRemoveAvatar),
                    style: TextButton.styleFrom(
                      foregroundColor: colorScheme.onPrimaryContainer,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _EditableAvatar extends StatelessWidget {
  const _EditableAvatar({
    required this.name,
    required this.avatarUrl,
    required this.selectedAvatarBytes,
    required this.isPickingAvatar,
    required this.onTap,
  });

  /// `null` while the profile is unknown, which shows a neutral placeholder.
  final String? name;
  final String? avatarUrl;
  final Uint8List? selectedAvatarBytes;
  final bool isPickingAvatar;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedAvatarBytes = this.selectedAvatarBytes;
    final name = this.name;

    return Semantics(
      button: true,
      label: context.l10n.profileChangeAvatarSemanticLabel,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: isPickingAvatar ? null : onTap,
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Container(
              padding: const EdgeInsets.all(5),
              decoration: BoxDecoration(
                color: colorScheme.surface.withValues(alpha: 0.62),
                shape: BoxShape.circle,
                border: Border.all(
                  color: colorScheme.onPrimaryContainer.withValues(alpha: 0.16),
                ),
              ),
              child: switch ((selectedAvatarBytes, name)) {
                (final Uint8List bytes, _) => ClipOval(
                  child: Image.memory(
                    bytes,
                    width: 108,
                    height: 108,
                    fit: BoxFit.cover,
                  ),
                ),
                (null, final String name) => Avatar(
                  name: name,
                  avatarUrl: avatarUrl,
                  radius: 54,
                ),
                (null, null) => const AvatarPlaceholder(radius: 54),
              },
            ),
            PositionedDirectional(
              end: 0,
              bottom: 4,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colorScheme.primary,
                  shape: BoxShape.circle,
                  border: Border.all(color: colorScheme.surface, width: 3),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: isPickingAvatar
                      ? SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: colorScheme.onPrimary,
                          ),
                        )
                      : Icon(
                          Icons.edit_rounded,
                          size: 18,
                          color: colorScheme.onPrimary,
                        ),
                ),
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
