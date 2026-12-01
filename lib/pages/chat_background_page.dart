import 'dart:async';

import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/services/chat_backgrounds.dart';
import 'package:meteor/widgets/chat_background.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/services/account_scope.dart';

const _tileWidth = 104.0;
const _tileHeight = 144.0;
const _tileRadius = BorderRadius.all(Radius.circular(12));

/// Chooses the background of the account, or with [roomId] of that room,
/// which can also go back to following the account.
class ChatBackgroundPage extends StatelessWidget {
  const ChatBackgroundPage({this.roomId, this.imagePicker, super.key});

  final String? roomId;

  /// Replaced in tests.
  final ImagePicker? imagePicker;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final store = context.account.chatBackgrounds;
    final solidPresets = ChatBackgroundPreset.values.where(
      (preset) => !preset.isGradient,
    );
    final gradientPresets = ChatBackgroundPreset.values.where(
      (preset) => preset.isGradient,
    );

    return Scaffold(
      appBar: AppBar(title: Text(l10n.chatBackgroundTitle)),
      body: ListenableBuilder(
        listenable: store,
        builder: (context, _) {
          final roomId = this.roomId;
          final selected = roomId == null
              ? store.accountBackground
              : store.roomOverride(roomId);
          bool isSelected(ChatBackground background) => selected == background;
          VoidCallback? whenReady(VoidCallback action) =>
              store.isReady ? action : null;
          Widget presetTile(ChatBackgroundPreset preset, int number) {
            final background = PresetChatBackground(preset);
            return _BackgroundTile(
              key: ValueKey('chat-background-${preset.id}'),
              background: background,
              semanticLabel: preset.isGradient
                  ? l10n.chatBackgroundGradientLabel(number)
                  : l10n.chatBackgroundSolidColorLabel(number),
              isSelected: isSelected(background),
              onTap: whenReady(() => _apply(store, background)),
            );
          }

          return SettingsListView(
            children: [
              _TileGroup(
                tiles: [
                  if (roomId != null)
                    _BackgroundTile(
                      key: const ValueKey('chat-background-account'),
                      background: store.accountBackground,
                      label: l10n.chatBackgroundFollowAccount,
                      isSelected: selected == null,
                      onTap: whenReady(
                        () => unawaited(store.clearRoomBackground(roomId)),
                      ),
                    ),
                  _BackgroundTile(
                    key: const ValueKey('chat-background-none'),
                    background: const PlainChatBackground(),
                    label: l10n.chatBackgroundNone,
                    isSelected: isSelected(const PlainChatBackground()),
                    onTap: whenReady(
                      () => _apply(store, const PlainChatBackground()),
                    ),
                  ),
                  _ImageTile(
                    selected: switch (selected) {
                      final ImageChatBackground image => image,
                      _ => null,
                    },
                    onTap: whenReady(() => unawaited(_pickImage(context))),
                  ),
                ],
              ),
              if (selected case final ImageChatBackground image)
                _ImageScrimSlider(image: image, roomId: roomId),
              _TileGroup(
                title: l10n.chatBackgroundSolidColors,
                tiles: [
                  for (final (index, preset) in solidPresets.indexed)
                    presetTile(preset, index + 1),
                ],
              ),
              _TileGroup(
                title: l10n.chatBackgroundGradients,
                tiles: [
                  for (final (index, preset) in gradientPresets.indexed)
                    presetTile(preset, index + 1),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  void _apply(ChatBackgroundStore store, ChatBackground background) {
    final roomId = this.roomId;
    unawaited(
      roomId == null
          ? store.setAccountBackground(background)
          : store.setRoomBackground(roomId, background),
    );
  }

  Future<void> _pickImage(BuildContext context) async {
    final unreadable = context.l10n.chatBackgroundImageUnreadable;
    final messenger = ScaffoldMessenger.of(context);
    // The picker can stay open for as long as the user likes, and an account
    // can end meanwhile, also without the user's doing.
    final account = context.account;
    bool isWanted() => context.mounted;

    try {
      final image = await (imagePicker ?? ImagePicker()).pickImage(
        source: ImageSource.gallery,
        requestFullMetadata: false,
      );
      if (image == null) {
        return;
      }
      await account.chatBackgrounds.adoptImage(
        image,
        isWanted: isWanted,
        roomId: roomId,
      );
    } on Exception catch (error) {
      if (!account.isDisposed) {
        showErrorSnackBarOn(
          messenger,
          unreadable,
          details: error.toString(),
          kind: ErrorVisibility.essential,
        );
      }
    }
  }
}

class _TileGroup extends StatelessWidget {
  const _TileGroup({required this.tiles, this.title});

  final String? title;
  final List<Widget> tiles;

  @override
  Widget build(BuildContext context) {
    return SettingsGroup(
      title: title,
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Wrap(spacing: 12, runSpacing: 12, children: tiles),
        ),
      ],
    );
  }
}

/// How much of a scrim covers [image] in the current brightness. The tile of
/// the image and any open timeline follow it while it moves.
class _ImageScrimSlider extends StatelessWidget {
  const _ImageScrimSlider({required this.image, required this.roomId});

  /// Steps that show a difference, in the percentage the slider tells.
  static const _step = 0.05;

  final ImageChatBackground image;
  final String? roomId;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final brightness = Theme.of(context).colorScheme.brightness;
    final store = context.account.chatBackgrounds;
    final title = switch (brightness) {
      Brightness.dark => l10n.chatBackgroundImageDimming,
      Brightness.light => l10n.chatBackgroundImageFading,
    };
    final scrim = image.scrimFor(brightness);
    final percent = '${(scrim * 100).round()}%';

    return SettingsGroup(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // The slider tells both itself.
              ExcludeSemantics(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(title, style: textTheme.bodyLarge),
                    Text(percent, style: textTheme.bodyMedium),
                  ],
                ),
              ),
              Semantics(
                label: title,
                child: Slider(
                  key: const ValueKey('chat-background-scrim'),
                  max: ImageChatBackground.maxScrim,
                  divisions: (ImageChatBackground.maxScrim / _step).round(),
                  label: percent,
                  value: scrim,
                  onChanged: (value) => store.previewImageScrim(
                    value,
                    brightness: brightness,
                    roomId: roomId,
                  ),
                  onChangeEnd: (_) => unawaited(store.saveImageScrim()),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ImageTile extends StatelessWidget {
  const _ImageTile({required this.selected, required this.onTap});

  final ImageChatBackground? selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final selected = this.selected;
    return _BackgroundTile(
      key: const ValueKey('chat-background-image'),
      background: selected ?? const PlainChatBackground(),
      label: context.l10n.chatBackgroundChooseImage,
      icon: selected == null ? Icons.add_photo_alternate_outlined : null,
      isSelected: selected != null,
      onTap: onTap,
    );
  }
}

/// A small timeline on [background], with two bubbles to judge it by.
class _BackgroundTile extends StatelessWidget {
  const _BackgroundTile({
    required this.background,
    required this.isSelected,
    required this.onTap,
    this.label,
    this.semanticLabel,
    this.icon,
    super.key,
  });

  final ChatBackground background;
  final bool isSelected;
  final VoidCallback? onTap;
  final String? label;

  /// For a tile without a [label].
  final String? semanticLabel;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final label = this.label;
    final icon = this.icon;

    return SizedBox(
      width: _tileWidth,
      child: Semantics(
        selected: isSelected,
        button: true,
        label: semanticLabel,
        child: InkWell(
          onTap: onTap,
          borderRadius: _tileRadius,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                height: _tileHeight,
                child: ClipRRect(
                  borderRadius: _tileRadius,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      ColoredBox(color: colorScheme.surface),
                      ChatBackgroundFill(
                        background: background,
                        decodeSize: const Size(_tileWidth, _tileHeight),
                      ),
                      if (icon == null)
                        const _SampleBubbles()
                      else
                        Icon(icon, color: colorScheme.onSurfaceVariant),
                      _TileOutline(isSelected: isSelected),
                    ],
                  ),
                ),
              ),
              if (label != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SampleBubbles extends StatelessWidget {
  const _SampleBubbles();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    Widget bubble(Color color, Alignment alignment, double width) => Align(
      alignment: alignment,
      child: Container(
        width: width,
        height: 16,
        decoration: BoxDecoration(
          color: color,
          borderRadius: const BorderRadius.all(Radius.circular(8)),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 6,
        children: [
          bubble(colorScheme.surfaceContainerHigh, Alignment.centerLeft, 56),
          bubble(colorScheme.primary, Alignment.centerRight, 44),
        ],
      ),
    );
  }
}

class _TileOutline extends StatelessWidget {
  const _TileOutline({required this.isSelected});

  final bool isSelected;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: _tileRadius,
        border: Border.all(
          color: isSelected ? colorScheme.primary : colorScheme.outlineVariant,
          width: isSelected ? 3 : 1,
        ),
      ),
      child: isSelected
          ? Align(
              alignment: AlignmentDirectional.topEnd,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Icon(
                  Icons.check_circle,
                  size: 20,
                  color: colorScheme.primary,
                ),
              ),
            )
          : null,
    );
  }
}
