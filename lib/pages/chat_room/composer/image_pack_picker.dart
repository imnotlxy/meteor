/// Custom emoticons and stickers: the image packs of the user and the room,
/// and the pickers that send or react with them.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/image_pack.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/attachments/image_size.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/one_at_a_time.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/mxc_image.dart';

/// Remembers the last pack list per room so the picker opens instantly and
/// refreshes in the background.
class ImagePackStore {
  static final ImagePackStore instance = ImagePackStore._();

  final Map<String, List<ImagePack>> _packsByRoomId = {};

  ImagePackStore._();

  void clear() {
    _packsByRoomId.clear();
  }

  List<ImagePack>? cached(String roomId) => _packsByRoomId[roomId];

  /// [requestedIn] is the session the packs were loaded in; packs that
  /// arrive after it ended are dropped.
  void store(
    String roomId,
    List<ImagePack> packs, {
    required AccountSession requestedIn,
  }) {
    if (requestedIn.isCurrent) {
      _packsByRoomId[roomId] = packs;
    }
  }
}

/// Whether a change sync reported in [changedRoomId], `null` for every room,
/// can touch [packs], the packs offered in [roomId], which include those
/// other rooms offer everywhere.
bool packChangeConcerns(
  String? changedRoomId,
  String roomId,
  List<ImagePack>? packs,
) =>
    changedRoomId == null ||
    changedRoomId == roomId ||
    (packs ?? const <ImagePack>[]).any((pack) => pack.roomId == changedRoomId);

/// Shortcodes are typed between colons, so colons and whitespace are
/// replaced; the result may be empty.
String _sanitizeShortcode(String text) {
  return text
      .trim()
      .replaceAll(RegExp(r'[\s:]+'), '_')
      .replaceAll(RegExp(r'_+'), '_')
      .replaceAll(RegExp(r'^_|_$'), '');
}

/// A short shortcode derived from free text such as a file name or sticker
/// alt text.
String shortcodeSuggestion(String text) {
  final shortcode = _sanitizeShortcode(text.toLowerCase());
  if (shortcode.isEmpty) {
    return 'sticker';
  }
  final runes = shortcode.runes.toList(growable: false);
  return runes.length <= 32 ? shortcode : String.fromCharCodes(runes.take(32));
}

enum ImagePackPickerTab { stickers, emoticons }

/// What the user picked in [ImagePackPickerSheet].
class ImagePackSelection {
  final ImagePackImage image;
  final ImagePackPickerTab tab;

  const ImagePackSelection({required this.image, required this.tab});
}

/// Bottom sheet for sending custom stickers and inserting custom emoticons
/// from MSC2545 image packs, and for managing the personal pack.
class ImagePackPickerSheet extends StatefulWidget {
  final String roomId;
  final ImagePicker imagePicker;
  final bool canSendStickers;

  const ImagePackPickerSheet({
    super.key,
    required this.roomId,
    required this.imagePicker,
    required this.canSendStickers,
  });

  @override
  State<ImagePackPickerSheet> createState() => _ImagePackPickerSheetState();
}

class _ImagePackPickerSheetState extends State<ImagePackPickerSheet> {
  late final StreamSubscription<String?> _packChanges;
  List<ImagePack>? _packs;
  late ImagePackPickerTab _tab;
  String? _selectedPackId;
  String? _error;
  bool _isBusy = false;
  final _addingImage = OneAtATime();

  /// Counts refreshes, so that one that was overtaken changes nothing.
  int _refreshes = 0;

  @override
  void initState() {
    super.initState();
    _tab = widget.canSendStickers
        ? ImagePackPickerTab.stickers
        : ImagePackPickerTab.emoticons;
    _packs = ImagePackStore.instance.cached(widget.roomId);
    _packChanges = HubEvents.imagePacksChanged.listen((changedRoomId) {
      if (packChangeConcerns(changedRoomId, widget.roomId, _packs)) {
        unawaited(_refresh());
      }
    });
    unawaited(_refresh());
  }

  @override
  void dispose() {
    unawaited(_packChanges.cancel());
    super.dispose();
  }

  Future<void> _refresh() async {
    final session = AccountSession.current;
    final refresh = ++_refreshes;
    try {
      final packs = await Hub.imagePacks(roomId: widget.roomId);
      if (refresh == _refreshes) {
        _applyPacks(packs, session);
      }
    } on HubException catch (error) {
      if (mounted && refresh == _refreshes) {
        setState(
          () => _error = hubErrorMessage(
            context.l10n,
            context.l10n.imagePackLoadFailed,
            error,
          ),
        );
      }
    }
  }

  void _applyPacks(List<ImagePack> packs, AccountSession session) {
    ImagePackStore.instance.store(widget.roomId, packs, requestedIn: session);
    if (!mounted) {
      return;
    }
    setState(() {
      _packs = packs;
      _error = null;
    });
  }

  List<ImagePackImage> _imagesFor(ImagePack pack) =>
      _tab == ImagePackPickerTab.stickers ? pack.stickers : pack.emoticons;

  /// The personal pack is always listed so it can be filled; other packs only
  /// when they have images for the current tab.
  List<ImagePack> get _visiblePacks => (_packs ?? const <ImagePack>[])
      .where((pack) => pack.isEditable || _imagesFor(pack).isNotEmpty)
      .toList(growable: false);

  ImagePack? _selectedPack(List<ImagePack> packs) {
    if (packs.isEmpty) {
      return null;
    }
    for (final pack in packs) {
      if (pack.id == _selectedPackId) {
        return pack;
      }
    }
    return packs.firstWhere(
      (pack) => _imagesFor(pack).isNotEmpty,
      orElse: () => packs.first,
    );
  }

  Future<void> _runPackEdit(Future<List<ImagePack>> Function() edit) async {
    setState(() {
      _isBusy = true;
      _error = null;
    });
    final session = AccountSession.current;
    try {
      _applyPacks(await edit(), session);
    } on HubException catch (error) {
      if (mounted) {
        setState(
          () => _error = hubErrorMessage(
            context.l10n,
            context.l10n.imagePackUpdateFailed,
            error,
          ),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isBusy = false);
      }
    }
  }

  Future<void> _addImage() async {
    final file = await widget.imagePicker.pickImage(
      source: ImageSource.gallery,
    );
    if (file == null || !mounted) {
      return;
    }
    final bytes = await file.readAsBytes();
    final size = await ImageSize.ofBytes(bytes);
    if (!mounted) {
      return;
    }
    if (size == null) {
      setState(() => _error = context.l10n.imagePackUnsupportedFormat);
      return;
    }

    final fileName = file.name;
    final extensionStart = fileName.lastIndexOf('.');
    final baseName = extensionStart > 0
        ? fileName.substring(0, extensionStart)
        : fileName;
    final details = await showDialog<_NewPackImageDetails>(
      context: context,
      builder: (context) => _NewPackImageDialog(
        bytes: bytes,
        suggestedShortcode: shortcodeSuggestion(baseName),
        initialTab: _tab,
      ),
    );
    if (details == null || !mounted) {
      return;
    }

    await _runPackEdit(
      () => Hub.uploadImageToUserPack(
        image: ImagePackImage(
          shortcode: details.shortcode,
          url: '',
          width: size.width.round(),
          height: size.height.round(),
          mimeType: file.mimeType ?? _imageMimeTypeForFileName(fileName),
          isSticker: details.isSticker,
          isEmoticon: details.isEmoticon,
        ),
        bytes: bytes,
        roomId: widget.roomId,
      ),
    );
  }

  Future<void> _removeImage(ImagePackImage image) async {
    final shouldRemove = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.imagePackRemoveTitle(image.shortcode)),
        content: Text(context.l10n.imagePackRemoveMessage),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(context.l10n.remove),
          ),
        ],
      ),
    );
    if (shouldRemove != true || !mounted) {
      return;
    }
    await _runPackEdit(
      () => Hub.removeImageFromUserPack(
        shortcode: image.shortcode,
        roomId: widget.roomId,
      ),
    );
  }

  Future<void> _setEnabledGlobally(ImagePack pack, bool enabled) async {
    final packRoomId = pack.roomId;
    final stateKey = pack.stateKey;
    if (packRoomId == null || stateKey == null) {
      return;
    }
    await _runPackEdit(
      () => Hub.setImagePackEnabledGlobally(
        packRoomId: packRoomId,
        stateKey: stateKey,
        enabled: enabled,
        roomId: widget.roomId,
      ),
    );
  }

  void _select(ImagePackImage image) {
    Navigator.of(context).pop(ImagePackSelection(image: image, tab: _tab));
  }

  @override
  Widget build(BuildContext context) {
    final packs = _visiblePacks;
    final selectedPack = _selectedPack(packs);
    final sheetHeight = math.min(MediaQuery.heightOf(context) * 0.62, 560.0);

    return SizedBox(
      height: sheetHeight,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SegmentedButton<ImagePackPickerTab>(
              segments: [
                ButtonSegment(
                  value: ImagePackPickerTab.stickers,
                  icon: const Icon(Icons.sticky_note_2_outlined),
                  label: Text(context.l10n.imagePackStickers),
                  enabled: widget.canSendStickers,
                ),
                ButtonSegment(
                  value: ImagePackPickerTab.emoticons,
                  icon: const Icon(Icons.emoji_emotions_outlined),
                  label: Text(context.l10n.imagePackEmoji),
                ),
              ],
              selected: {_tab},
              showSelectedIcon: false,
              onSelectionChanged: (selection) =>
                  setState(() => _tab = selection.single),
            ),
          ),
          const SizedBox(height: 12),
          if (packs.isNotEmpty)
            _ImagePackStrip(
              packs: packs,
              selectedPackId: selectedPack?.id,
              tab: _tab,
              onSelected: (pack) => setState(() => _selectedPackId = pack.id),
            ),
          SizedBox(
            height: 2,
            child: _isBusy ? const LinearProgressIndicator() : null,
          ),
          if (_error case final error?)
            _ImagePackErrorBanner(
              message: error,
              onDismiss: () => setState(() => _error = null),
            ),
          Expanded(
            child: LoadingTransition(
              child: _packs == null
                  ? const DelayedProgressIndicator()
                  : selectedPack == null
                  ? const SizedBox.shrink()
                  : _ImagePackContent(
                      pack: selectedPack,
                      images: _imagesFor(selectedPack),
                      tab: _tab,
                      isBusy: _isBusy,
                      onSelect: _select,
                      onAdd: () => unawaited(_addingImage.run(_addImage)),
                      onRemove: _removeImage,
                      onSetEnabledGlobally: (enabled) =>
                          _setEnabledGlobally(selectedPack, enabled),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

String _imageMimeTypeForFileName(String fileName) {
  final extension = fileName.split('.').last.toLowerCase();
  return switch (extension) {
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    _ => 'image/png',
  };
}

/// Horizontal row of pack icons for switching between packs.
class _ImagePackStrip extends StatelessWidget {
  final List<ImagePack> packs;
  final String? selectedPackId;
  final ImagePackPickerTab tab;
  final ValueChanged<ImagePack> onSelected;

  const _ImagePackStrip({
    required this.packs,
    required this.selectedPackId,
    required this.tab,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 56,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: packs.length,
        separatorBuilder: (context, index) => const SizedBox(width: 4),
        itemBuilder: (context, index) {
          final pack = packs[index];
          return _ImagePackStripItem(
            pack: pack,
            tab: tab,
            isSelected: pack.id == selectedPackId,
            onTap: () => onSelected(pack),
          );
        },
      ),
    );
  }
}

class _ImagePackStripItem extends StatelessWidget {
  final ImagePack pack;
  final ImagePackPickerTab tab;
  final bool isSelected;
  final VoidCallback onTap;

  const _ImagePackStripItem({
    required this.pack,
    required this.tab,
    required this.isSelected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final images = tab == ImagePackPickerTab.stickers
        ? pack.stickers
        : pack.emoticons;
    // The personal pack keeps its own icon so it stays recognizable when it
    // holds images copied from a room pack.
    final iconUrl =
        pack.avatarUrl ??
        (pack.isEditable || images.isEmpty ? null : images.first.url);

    return Tooltip(
      message: pack.displayName,
      child: Material(
        type: isSelected ? MaterialType.canvas : MaterialType.transparency,
        color: isSelected ? colorScheme.secondaryContainer : null,
        borderRadius: BorderRadius.circular(16),
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: SizedBox.square(
            dimension: 56,
            child: Center(
              child: iconUrl == null
                  ? Icon(
                      pack.isEditable
                          ? Icons.person_outline
                          : Icons.collections_outlined,
                      color: isSelected
                          ? colorScheme.onSecondaryContainer
                          : colorScheme.onSurfaceVariant,
                    )
                  : MxcImage(url: iconUrl, width: 36, height: 36),
            ),
          ),
        ),
      ),
    );
  }
}

class _ImagePackErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onDismiss;

  const _ImagePackErrorBanner({required this.message, required this.onDismiss});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Material(
      color: colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 4, 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                message,
                style: TextStyle(color: colorScheme.onErrorContainer),
              ),
            ),
            IconButton(
              tooltip: context.l10n.imagePackDismiss,
              icon: const Icon(Icons.close),
              color: colorScheme.onErrorContainer,
              onPressed: onDismiss,
            ),
          ],
        ),
      ),
    );
  }
}

/// The selected pack: its title and actions above a grid of its images.
class _ImagePackContent extends StatelessWidget {
  final ImagePack pack;
  final List<ImagePackImage> images;
  final ImagePackPickerTab tab;
  final bool isBusy;
  final ValueChanged<ImagePackImage> onSelect;
  final VoidCallback onAdd;
  final ValueChanged<ImagePackImage> onRemove;
  final ValueChanged<bool> onSetEnabledGlobally;

  const _ImagePackContent({
    required this.pack,
    required this.images,
    required this.tab,
    required this.isBusy,
    required this.onSelect,
    required this.onAdd,
    required this.onRemove,
    required this.onSetEnabledGlobally,
  });

  @override
  Widget build(BuildContext context) {
    final isStickers = tab == ImagePackPickerTab.stickers;
    final canAdd = pack.isEditable && !isBusy;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ImagePackHeader(
          pack: pack,
          isBusy: isBusy,
          onSetEnabledGlobally: onSetEnabledGlobally,
        ),
        Expanded(
          child: images.isEmpty
              ? _ImagePackEmptyState(
                  isStickers: isStickers,
                  isEditable: pack.isEditable,
                  onAdd: canAdd ? onAdd : null,
                )
              : GridView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                  gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: isStickers ? 104 : 56,
                    mainAxisSpacing: 4,
                    crossAxisSpacing: 4,
                  ),
                  itemCount: images.length + (pack.isEditable ? 1 : 0),
                  itemBuilder: (context, index) {
                    if (pack.isEditable && index == 0) {
                      return _AddPackImageTile(onTap: canAdd ? onAdd : null);
                    }
                    final image = images[index - (pack.isEditable ? 1 : 0)];
                    return _PackImageTile(
                      image: image,
                      padding: isStickers ? 6 : 8,
                      onTap: () => onSelect(image),
                      onLongPress: pack.isEditable && !isBusy
                          ? () => onRemove(image)
                          : null,
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _ImagePackHeader extends StatelessWidget {
  final ImagePack pack;
  final bool isBusy;
  final ValueChanged<bool> onSetEnabledGlobally;

  const _ImagePackHeader({
    required this.pack,
    required this.isBusy,
    required this.onSetEnabledGlobally,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final subtitle = switch (pack.source) {
      ImagePackSource.user => l10n.imagePackSourceUser,
      ImagePackSource.room => l10n.imagePackSourceRoom,
      ImagePackSource.global => l10n.imagePackSourceGlobal,
    };

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 12, 8),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  pack.displayName,
                  style: textTheme.titleSmall,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                Text(
                  subtitle,
                  style: textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
          if (!pack.isEditable) ...[
            Text(l10n.imagePackAllRooms, style: textTheme.labelMedium),
            const SizedBox(width: 8),
            Switch(
              value: pack.isEnabledGlobally,
              onChanged: isBusy ? null : onSetEnabledGlobally,
            ),
          ],
        ],
      ),
    );
  }
}

class _PackImageTile extends StatelessWidget {
  final ImagePackImage image;
  final double padding;
  final VoidCallback? onTap;
  final VoidCallback? onLongPress;

  const _PackImageTile({
    required this.image,
    required this.padding,
    required this.onTap,
    required this.onLongPress,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: ':${image.shortcode}:',
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        onLongPress: onLongPress,
        onSecondaryTap: onLongPress,
        child: Padding(
          padding: EdgeInsets.all(padding),
          child: LayoutBuilder(
            builder: (context, constraints) => MxcImage(
              url: image.url,
              width: constraints.maxWidth,
              height: constraints.maxHeight,
              semanticLabel: image.label,
            ),
          ),
        ),
      ),
    );
  }
}

class _AddPackImageTile extends StatelessWidget {
  final VoidCallback? onTap;

  const _AddPackImageTile({required this.onTap});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: Material(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Tooltip(
            message: context.l10n.imagePackAddToMyPack,
            child: Icon(
              Icons.add_photo_alternate_outlined,
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}

class _ImagePackEmptyState extends StatelessWidget {
  final bool isStickers;
  final bool isEditable;
  final VoidCallback? onAdd;

  const _ImagePackEmptyState({
    required this.isStickers,
    required this.isEditable,
    required this.onAdd,
  });

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final kind = isStickers ? 'stickers' : 'emoticons';

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              isStickers
                  ? Icons.sticky_note_2_outlined
                  : Icons.emoji_emotions_outlined,
              size: 48,
              color: colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text(l10n.imagePackEmptyTitle(kind), style: textTheme.titleMedium),
            const SizedBox(height: 8),
            Text(
              isEditable
                  ? l10n.imagePackEmptyEditable
                  : l10n.imagePackEmptyReadOnly(kind),
              textAlign: TextAlign.center,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (isEditable) ...[
              const SizedBox(height: 16),
              FilledButton.tonalIcon(
                onPressed: onAdd,
                icon: const Icon(Icons.add_photo_alternate_outlined),
                label: Text(
                  isStickers
                      ? l10n.imagePackAddSticker
                      : l10n.imagePackAddEmoji,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _NewPackImageDetails {
  final String shortcode;
  final bool isSticker;
  final bool isEmoticon;

  const _NewPackImageDetails({
    required this.shortcode,
    required this.isSticker,
    required this.isEmoticon,
  });
}

/// Asks for the shortcode and usage of an image being added to the personal
/// pack.
class _NewPackImageDialog extends StatefulWidget {
  final Uint8List bytes;
  final String suggestedShortcode;
  final ImagePackPickerTab initialTab;

  const _NewPackImageDialog({
    required this.bytes,
    required this.suggestedShortcode,
    required this.initialTab,
  });

  @override
  State<_NewPackImageDialog> createState() => _NewPackImageDialogState();
}

class _NewPackImageDialogState extends State<_NewPackImageDialog> {
  late final TextEditingController _shortcodeController = TextEditingController(
    text: widget.suggestedShortcode,
  );
  late Set<ImagePackPickerTab> _usages = {widget.initialTab};

  @override
  void dispose() {
    _shortcodeController.dispose();
    super.dispose();
  }

  String get _shortcode => _sanitizeShortcode(_shortcodeController.text);

  void _submit() {
    final shortcode = _shortcode;
    if (shortcode.isEmpty) {
      return;
    }
    Navigator.of(context).pop(
      _NewPackImageDetails(
        shortcode: shortcode,
        isSticker: _usages.contains(ImagePackPickerTab.stickers),
        isEmoticon: _usages.contains(ImagePackPickerTab.emoticons),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return AlertDialog(
      title: Text(l10n.imagePackAddToMyPack),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 128,
              width: 128,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: colorScheme.surfaceContainerHighest,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Image.memory(widget.bytes, fit: BoxFit.contain),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: _shortcodeController,
              autofocus: true,
              decoration: InputDecoration(
                labelText: l10n.imagePackShortcode,
                prefixText: ':',
                suffixText: ':',
                helperText: l10n.imagePackShortcodeHelper,
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _submit(),
            ),
            const SizedBox(height: 16),
            SegmentedButton<ImagePackPickerTab>(
              segments: [
                ButtonSegment(
                  value: ImagePackPickerTab.stickers,
                  label: Text(l10n.imagePackSticker),
                ),
                ButtonSegment(
                  value: ImagePackPickerTab.emoticons,
                  label: Text(l10n.imagePackEmoji),
                ),
              ],
              selected: _usages,
              multiSelectionEnabled: true,
              onSelectionChanged: (selection) =>
                  setState(() => _usages = selection),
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
          onPressed: _shortcode.isEmpty ? null : _submit,
          child: Text(l10n.imagePackAdd),
        ),
      ],
    );
  }
}

/// The custom emoji tab of the reaction picker: emoticons of every available
/// pack, grouped by pack and searchable by shortcode. Pops the picked one
/// as a [MessageMenuReaction].
class ReactionEmoticonPicker extends StatefulWidget {
  final String roomId;
  final bool Function(String key) isReactionPending;

  const ReactionEmoticonPicker({
    super.key,
    required this.roomId,
    required this.isReactionPending,
  });

  @override
  State<ReactionEmoticonPicker> createState() => _ReactionEmoticonPickerState();
}

class _ReactionEmoticonPickerState extends State<ReactionEmoticonPicker> {
  final TextEditingController _searchController = TextEditingController();
  late final StreamSubscription<String?> _packChanges;
  List<ImagePack>? _packs;
  String? _error;

  /// Counts refreshes, so that one that was overtaken changes nothing.
  int _refreshes = 0;

  @override
  void initState() {
    super.initState();
    _packs = ImagePackStore.instance.cached(widget.roomId);
    _packChanges = HubEvents.imagePacksChanged.listen((changedRoomId) {
      if (packChangeConcerns(changedRoomId, widget.roomId, _packs)) {
        unawaited(_refresh());
      }
    });
    unawaited(_refresh());
  }

  @override
  void dispose() {
    unawaited(_packChanges.cancel());
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    final session = AccountSession.current;
    final refresh = ++_refreshes;
    try {
      final packs = await Hub.imagePacks(roomId: widget.roomId);
      if (refresh != _refreshes) {
        return;
      }
      ImagePackStore.instance.store(widget.roomId, packs, requestedIn: session);
      if (mounted) {
        setState(() {
          _packs = packs;
          _error = null;
        });
      }
    } on HubException catch (error) {
      if (mounted && refresh == _refreshes) {
        setState(
          () => _error = hubErrorMessage(
            context.l10n,
            context.l10n.imagePackLoadFailed,
            error,
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final packs = _packs;
    final query = _searchController.text;
    final sections = [
      for (final pack in packs ?? const <ImagePack>[])
        if (pack.emoticonsMatching(query) case final images
            when images.isNotEmpty)
          (pack: pack, images: images),
    ];

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
          child: TextField(
            controller: _searchController,
            decoration: InputDecoration(
              labelText: context.l10n.imagePackSearchCustomEmoji,
              hintText: context.l10n.imagePackSearchHint,
              prefixIcon: const Icon(Icons.search_rounded),
              isDense: true,
              border: const OutlineInputBorder(),
            ),
            onChanged: (_) => setState(() {}),
          ),
        ),
        Expanded(
          child: LoadingTransition(
            child: switch ((packs, sections.isEmpty)) {
              (null, _) when _error == null => const DelayedProgressIndicator(),
              (_, true) => _ReactionEmoticonEmptyState(
                message:
                    _error ??
                    (query.trim().isEmpty
                        ? context.l10n.imagePackNoCustomEmoji
                        : context.l10n.imagePackNoCustomEmojiMatch(
                            query.trim(),
                          )),
              ),
              _ => CustomScrollView(
                slivers: [
                  for (final section in sections) ...[
                    SliverToBoxAdapter(
                      child: _ReactionEmoticonPackHeader(pack: section.pack),
                    ),
                    SliverPadding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      sliver: SliverGrid.builder(
                        gridDelegate:
                            const SliverGridDelegateWithFixedCrossAxisCount(
                              crossAxisCount: 8,
                              mainAxisSpacing: 6,
                              crossAxisSpacing: 6,
                            ),
                        itemCount: section.images.length,
                        itemBuilder: (context, index) {
                          final image = section.images[index];
                          final isPending = widget.isReactionPending(image.url);
                          return Opacity(
                            opacity: isPending ? 0.5 : 1,
                            child: _PackImageTile(
                              image: image,
                              padding: 4,
                              onTap: isPending
                                  ? null
                                  : () => Navigator.of(context).pop(
                                      MessageMenuReaction(
                                        image.url,
                                        shortcode: image.shortcode,
                                      ),
                                    ),
                              onLongPress: null,
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                  const SliverToBoxAdapter(child: SizedBox(height: 12)),
                ],
              ),
            },
          ),
        ),
      ],
    );
  }
}

class _ReactionEmoticonPackHeader extends StatelessWidget {
  final ImagePack pack;

  const _ReactionEmoticonPackHeader({required this.pack});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 6),
      child: Text(
        pack.displayName,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

class _ReactionEmoticonEmptyState extends StatelessWidget {
  final String message;

  const _ReactionEmoticonEmptyState({required this.message});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Text(
          message,
          textAlign: TextAlign.center,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}
