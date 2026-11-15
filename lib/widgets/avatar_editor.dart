import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';
import 'package:meteor/widgets/avatar.dart';

import 'close_menu_on_back.dart';

/// An avatar as it will be after saving, with a camera button on its corner
/// to choose a new image or remove the current one: a menu on desktops, a
/// bottom sheet on phones. Shared by the account, room and new space editors
/// so changing an avatar works the same everywhere.
class AvatarEditor extends StatelessWidget {
  /// Shown while no new image is picked: the stored avatar, or what replaces
  /// it once a pending removal is saved.
  final Widget avatar;
  final Uint8List? pickedBytes;
  final double radius;
  final bool isSpace;

  /// Read by screen readers and shown as the camera button's tooltip.
  final String label;
  final bool canEdit;
  final bool isPicking;

  /// The colour around the avatar, so the camera button's ring separates it
  /// from the image beneath. Defaults to a dialog's surface.
  final Color? backgroundColor;
  final VoidCallback? onPick;
  final VoidCallback? onRemove;

  const AvatarEditor({
    super.key,
    required this.avatar,
    required this.pickedBytes,
    required this.radius,
    required this.label,
    required this.onPick,
    required this.onRemove,
    this.isSpace = false,
    this.canEdit = true,
    this.isPicking = false,
    this.backgroundColor,
  });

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
    final pickedBytes = this.pickedBytes;
    final onPick = this.onPick;

    return MenuAnchor(
      menuChildren: [
        MenuItemButton(
          leadingIcon: const Icon(Icons.photo_library_outlined),
          onPressed: onPick,
          child: Text(l10n.avatarChooseImage),
        ),
        MenuItemButton(
          leadingIcon: const Icon(Icons.delete_outline),
          onPressed: onRemove,
          child: Text(l10n.avatarRemove),
        ),
      ],
      builder: (context, menu, child) {
        final onTap = onPick != null && !isPicking
            ? () => unawaited(_chooseAction(context, menu, onPick))
            : null;
        return CloseMenuOnBack(
          child: Semantics(
            button: canEdit,
            enabled: onTap != null,
            label: label,
            onTap: onTap,
            excludeSemantics: true,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                InkWell(
                  customBorder: isSpace
                      ? RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(radius / 2),
                        )
                      : const CircleBorder(),
                  onTap: onTap,
                  child: pickedBytes != null
                      ? PickedAvatarImage(
                          bytes: pickedBytes,
                          radius: radius,
                          isSpace: isSpace,
                        )
                      : avatar,
                ),
                if (canEdit)
                  PositionedDirectional(
                    end: -6,
                    bottom: -6,
                    child: _AvatarEditBadge(
                      tooltip: label,
                      isPicking: isPicking,
                      ringColor:
                          backgroundColor ??
                          Theme.of(context).colorScheme.surfaceContainerHigh,
                      onTap: onTap,
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _AvatarEditBadge extends StatelessWidget {
  final String tooltip;
  final bool isPicking;
  final Color ringColor;
  final VoidCallback? onTap;

  const _AvatarEditBadge({
    required this.tooltip,
    required this.isPicking,
    required this.ringColor,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const size = 36.0;

    return DecoratedBox(
      decoration: BoxDecoration(color: ringColor, shape: BoxShape.circle),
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
                tooltip: tooltip,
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
              title: Text(l10n.avatarChooseImage),
              onTap: () => Navigator.of(context).pop(_AvatarAction.pick),
            ),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 24),
              leading: const Icon(Icons.delete_outline),
              title: Text(l10n.avatarRemove),
              onTap: () => Navigator.of(context).pop(_AvatarAction.remove),
            ),
          ],
        ),
      ),
    );
  }
}
