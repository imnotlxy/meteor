import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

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
  late final StreamSubscription _accountInfoSubscription;
  late final StreamSubscription _profileUpdateSubscription;
  AccountProfile? _profile;
  Uint8List? _selectedAvatarBytes;
  String? _selectedAvatarContentType;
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
    _accountInfoSubscription = AccountInfoResponse.rustSignalStream.listen(
      _handleAccountInfoResponse,
    );
    _profileUpdateSubscription = UpdateAccountProfileResponse.rustSignalStream
        .listen(_handleProfileUpdateResponse);
    RequestAccountInfo().sendSignalToRust();
  }

  @override
  void dispose() {
    _displayNameController
      ..removeListener(_handleDisplayNameChanged)
      ..dispose();
    _accountInfoSubscription.cancel();
    _profileUpdateSubscription.cancel();
    super.dispose();
  }

  bool get _hasAvatarChange => _selectedAvatarBytes != null;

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

    return Scaffold(
      appBar: AppBar(title: const Text('Profile')),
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
                  isLoading: _isLoading,
                  isPickingAvatar: _isPickingAvatar,
                  onAvatarTap: _pickAvatarFromGallery,
                ),
                const SizedBox(height: 24),
                TextField(
                  controller: _displayNameController,
                  enabled: !_isSaving,
                  textInputAction: TextInputAction.done,
                  textCapitalization: TextCapitalization.words,
                  decoration: InputDecoration(
                    labelText: 'Display name',
                    hintText: 'How others see you',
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
                  title: 'Make it recognisable',
                  body:
                      'Your profile is synced to Matrix, so friends and rooms can show your latest avatar and display name.',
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
                  label: Text(_isSaving ? 'Saving...' : 'Save changes'),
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

  void _handleAccountInfoResponse(dynamic signalPack) {
    final response = signalPack.message as AccountInfoResponse;
    final profile = response.toUiModel();
    if (!mounted || profile == null) {
      return;
    }

    final shouldUseServerDisplayName =
        !_hasDisplayNameChange && _selectedAvatarBytes == null && !_isSaving;
    setState(() {
      _isLoading = false;
      _profile = profile;
      if (shouldUseServerDisplayName) {
        _displayNameController.text = profile.displayName;
      }
    });
  }

  void _handleProfileUpdateResponse(dynamic signalPack) {
    if (!mounted || !_isSaving) {
      return;
    }

    final response = signalPack.message as UpdateAccountProfileResponse;
    if (!response.success) {
      setState(() {
        _isSaving = false;
      });
      final message = response.error == null
          ? 'Could not update profile'
          : 'Could not update profile: ${response.error}';
      _showSnackBar(message);
      return;
    }

    final updatedProfile = response.toUiModel();
    if (updatedProfile == null) {
      setState(() {
        _isSaving = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Profile updated, but account info is unavailable'),
        ),
      );
      return;
    }

    Navigator.of(context).pop(updatedProfile);
  }

  Future<void> _pickAvatarFromGallery() async {
    if (_isSaving || _isPickingAvatar) {
      return;
    }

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
        _showSnackBar('Choose an image smaller than 10 MB');
        return;
      }

      final bytes = await image.readAsBytes();
      if (bytes.isEmpty) {
        _showSnackBar('Could not read the selected image');
        return;
      }
      if (bytes.length > _maxAvatarBytes) {
        _showSnackBar('Choose an image smaller than 10 MB');
        return;
      }

      final contentType = _contentTypeForImage(image, bytes);
      if (contentType == null) {
        _showSnackBar('Choose a JPG, PNG, GIF, or WebP image');
        return;
      }

      setState(() {
        _selectedAvatarBytes = bytes;
        _selectedAvatarContentType = contentType;
      });
      _showSnackBar('Avatar selected. Tap Save changes to upload it.');
    } catch (error) {
      if (!mounted) {
        return;
      }
      _showSnackBar('Could not open image picker: $error');
    } finally {
      if (mounted) {
        setState(() {
          _isPickingAvatar = false;
        });
      }
    }
  }

  void _saveProfile() {
    if (!_canSave) {
      return;
    }

    final displayName = _displayNameController.text.trim();
    setState(() {
      _isSaving = true;
    });

    UpdateAccountProfileRequest(
      displayName: _hasDisplayNameChange ? displayName : null,
      updateAvatar: _hasAvatarChange,
      avatarContentType: _selectedAvatarContentType,
    ).sendSignalToRust(_selectedAvatarBytes ?? Uint8List(0));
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
    required this.isLoading,
    required this.isPickingAvatar,
    required this.onAvatarTap,
  });

  final AccountProfile? profile;
  final Uint8List? selectedAvatarBytes;
  final bool isLoading;
  final bool isPickingAvatar;
  final VoidCallback onAvatarTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final profile = this.profile;
    final displayName =
        profile?.displayName ?? (isLoading ? 'Loading...' : 'Unknown user');
    final matrixId = profile?.matrixId ?? 'Matrix profile';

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
        boxShadow: [
          BoxShadow(
            color: colorScheme.shadow.withValues(alpha: 0.14),
            blurRadius: 28,
            offset: const Offset(0, 14),
          ),
        ],
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            _EditableAvatar(
              name: displayName,
              avatarUrl: profile?.avatarUrl,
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
                    ? 'Opening picker...'
                    : selectedAvatarBytes == null
                    ? 'Change avatar'
                    : 'Avatar selected',
              ),
              style: OutlinedButton.styleFrom(
                foregroundColor: colorScheme.onPrimaryContainer,
                side: BorderSide(
                  color: colorScheme.onPrimaryContainer.withValues(alpha: 0.36),
                ),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18),
                ),
              ),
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

  final String name;
  final String? avatarUrl;
  final Uint8List? selectedAvatarBytes;
  final bool isPickingAvatar;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final selectedAvatarBytes = this.selectedAvatarBytes;

    return Semantics(
      button: true,
      label: 'Change profile avatar',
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
              child: selectedAvatarBytes == null
                  ? Avatar(name: name, avatarUrl: avatarUrl, radius: 54)
                  : ClipOval(
                      child: Image.memory(
                        selectedAvatarBytes,
                        width: 108,
                        height: 108,
                        fit: BoxFit.cover,
                      ),
                    ),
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

    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: colorScheme.outlineVariant),
      ),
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
                    style: Theme.of(context).textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    body,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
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
