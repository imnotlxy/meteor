/// The emoji picker of reactions: the account's recently used emoji, the
/// user's own emoji, an optional tab of image pack emoticons, and the Unicode
/// emoji groups, searchable by English and Chinese names and keywords.
library;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/custom_emoji.dart';
import 'package:meteor/services/emoji_preferences.dart';
import 'package:meteor/theme/app_fonts.dart';
import 'package:meteor/unicode/emoji_catalog.dart';
import 'package:meteor/widgets/emoji_spans.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';

const _gridColumns = 8;
const _gridPadding = EdgeInsets.all(12);
const _gridSpacing = 6.0;

/// How close to the top or bottom of "My emoji" a dragged emoji scrolls it.
const _autoScrollEdge = 48.0;

extension EmojiGroupLabel on EmojiGroup {
  String label(AppLocalizations l10n) => switch (this) {
    EmojiGroup.smileysAndEmotion => l10n.emojiGroupSmileysAndEmotion,
    EmojiGroup.peopleAndBody => l10n.emojiGroupPeopleAndBody,
    EmojiGroup.animalsAndNature => l10n.emojiGroupAnimalsAndNature,
    EmojiGroup.foodAndDrink => l10n.emojiGroupFoodAndDrink,
    EmojiGroup.travelAndPlaces => l10n.emojiGroupTravelAndPlaces,
    EmojiGroup.activities => l10n.emojiGroupActivities,
    EmojiGroup.objects => l10n.emojiGroupObjects,
    EmojiGroup.symbols => l10n.emojiGroupSymbols,
  };

  IconData get icon => switch (this) {
    EmojiGroup.smileysAndEmotion => Icons.emoji_emotions_outlined,
    EmojiGroup.peopleAndBody => Icons.emoji_people_outlined,
    EmojiGroup.animalsAndNature => Icons.emoji_nature_outlined,
    EmojiGroup.foodAndDrink => Icons.emoji_food_beverage_outlined,
    EmojiGroup.travelAndPlaces => Icons.emoji_transportation_outlined,
    EmojiGroup.activities => Icons.emoji_events_outlined,
    EmojiGroup.objects => Icons.emoji_objects_outlined,
    EmojiGroup.symbols => Icons.emoji_symbols_outlined,
  };
}

extension EmojiSkinToneLabel on EmojiSkinTone {
  String label(AppLocalizations l10n) => switch (this) {
    EmojiSkinTone.none => l10n.emojiSkinToneNone,
    EmojiSkinTone.light => l10n.emojiSkinToneLight,
    EmojiSkinTone.mediumLight => l10n.emojiSkinToneMediumLight,
    EmojiSkinTone.medium => l10n.emojiSkinToneMedium,
    EmojiSkinTone.mediumDark => l10n.emojiSkinToneMediumDark,
    EmojiSkinTone.dark => l10n.emojiSkinToneDark,
  };
}

bool _usesChineseNames(BuildContext context) =>
    Localizations.localeOf(context).languageCode == 'zh';

/// Whether drags start right away, as with a mouse, rather than after a long
/// press that would otherwise scroll the grid on touch screens.
bool _dragsImmediately(BuildContext context) =>
    switch (Theme.of(context).platform) {
      TargetPlatform.linux ||
      TargetPlatform.macOS ||
      TargetPlatform.windows => true,
      _ => false,
    };

/// An extra tab of the picker, such as image pack emoticons.
class EmojiPickerTab {
  const EmojiPickerTab({
    required this.icon,
    required this.label,
    required this.child,
  });

  final IconData icon;
  final String label;
  final Widget child;
}

/// Picks an emoji: [onSelected] gets the picked emoji in [skinTone], or in
/// the skin tone chosen from the variants of a long press or right click.
///
/// Without [customEmoji] there is no "My emoji" tab, and without any
/// [recentEmoji] when it opens no "Recently used" tab. [isEnabled] dims
/// emoji that cannot be picked right now, such as reactions still being sent.
class EmojiPicker extends StatefulWidget {
  const EmojiPicker({
    super.key,
    required this.onSelected,
    this.customEmoji,
    this.recentEmoji,
    this.extraTab,
    this.isEnabled,
    this.skinTone = EmojiSkinTone.none,
  });

  final ValueChanged<String> onSelected;
  final CustomEmojiController? customEmoji;

  /// Most used first.
  final ValueListenable<List<String>>? recentEmoji;
  final EmojiPickerTab? extraTab;
  final bool Function(String emoji)? isEnabled;
  final EmojiSkinTone skinTone;

  @override
  State<EmojiPicker> createState() => _EmojiPickerState();
}

class _EmojiPickerState extends State<EmojiPicker>
    with SingleTickerProviderStateMixin {
  final _searchController = TextEditingController();
  late final TabController _tabController;

  /// Decided once, as tabs cannot come and go while the picker is open.
  late final bool _hasRecentTab = widget.recentEmoji?.value.isNotEmpty ?? false;

  int get _leadingTabCount =>
      (_hasRecentTab ? 1 : 0) +
      (widget.customEmoji == null ? 0 : 1) +
      (widget.extraTab == null ? 0 : 1);

  @override
  void initState() {
    super.initState();
    final hasCustomEmoji = widget.customEmoji?.value.isNotEmpty ?? false;
    _tabController = TabController(
      length: _leadingTabCount + EmojiGroup.values.length,
      // Opens on the recently used or the user's own emoji once there are
      // any, and on the first emoji group before that rather than on an
      // empty tab.
      initialIndex: _hasRecentTab || hasCustomEmoji ? 0 : _leadingTabCount,
      vsync: this,
    );
    _searchController.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _searchController.dispose();
    _tabController.dispose();
    super.dispose();
  }

  bool _isEnabled(String emoji) => widget.isEnabled?.call(emoji) ?? true;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final customEmoji = widget.customEmoji;
    final extraTab = widget.extraTab;
    final query = _searchController.text;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
          child: TextField(
            controller: _searchController,
            decoration: InputDecoration(
              isDense: true,
              hintText: l10n.emojiSearchHint,
              prefixIcon: const Icon(Icons.search),
              suffixIcon: query.isEmpty
                  ? null
                  : IconButton(
                      tooltip: MaterialLocalizations.of(context)
                          .deleteButtonTooltip,
                      icon: const Icon(Icons.close),
                      onPressed: _searchController.clear,
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
        ),
        if (query.trim().isNotEmpty)
          Expanded(
            child: _EmojiSearchResults(
              query: query,
              customEmoji: customEmoji,
              skinTone: widget.skinTone,
              isEnabled: _isEnabled,
              onSelected: widget.onSelected,
            ),
          )
        else ...[
          TabBar(
            controller: _tabController,
            labelColor: colorScheme.primary,
            unselectedLabelColor: colorScheme.onSurfaceVariant,
            indicatorColor: colorScheme.primary,
            labelPadding: EdgeInsets.zero,
            tabs: [
              if (_hasRecentTab)
                _IconTab(icon: Icons.history, label: l10n.recentEmojiTab),
              if (customEmoji != null)
                _IconTab(icon: Icons.star_outline, label: l10n.customEmojiTab),
              if (extraTab != null)
                _IconTab(icon: extraTab.icon, label: extraTab.label),
              for (final group in EmojiGroup.values)
                _IconTab(icon: group.icon, label: group.label(l10n)),
            ],
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                if (widget.recentEmoji case final recentEmoji?
                    when _hasRecentTab)
                  _RecentEmojiGrid(
                    recentEmoji: recentEmoji,
                    isEnabled: _isEnabled,
                    onSelected: widget.onSelected,
                  ),
                if (customEmoji != null)
                  CustomEmojiSection(
                    controller: customEmoji,
                    skinTone: widget.skinTone,
                    isEnabled: _isEnabled,
                    onSelected: widget.onSelected,
                  ),
                ?extraTab?.child,
                for (final group in EmojiGroup.values)
                  _EmojiGrid(
                    emojis: EmojiCatalog.group(group),
                    skinTone: widget.skinTone,
                    isEnabled: _isEnabled,
                    onSelected: widget.onSelected,
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _IconTab extends StatelessWidget {
  const _IconTab({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Tab(icon: Icon(icon, semanticLabel: label), height: 40),
    );
  }
}

class _EmojiGrid extends StatelessWidget {
  const _EmojiGrid({
    required this.emojis,
    required this.skinTone,
    required this.isEnabled,
    required this.onSelected,
  });

  final List<CatalogEmoji> emojis;
  final EmojiSkinTone skinTone;
  final bool Function(String emoji) isEnabled;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return GridView.builder(
      padding: _gridPadding,
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: _gridColumns,
        mainAxisSpacing: _gridSpacing,
        crossAxisSpacing: _gridSpacing,
      ),
      itemCount: emojis.length,
      itemBuilder: (context, index) => _CatalogEmojiButton(
        entry: emojis[index],
        skinTone: skinTone,
        isEnabled: isEnabled,
        onSelected: onSelected,
      ),
    );
  }
}

/// The recently used emoji as they were used, skin tones included.
class _RecentEmojiGrid extends StatelessWidget {
  const _RecentEmojiGrid({
    required this.recentEmoji,
    required this.isEnabled,
    required this.onSelected,
  });

  final ValueListenable<List<String>> recentEmoji;
  final bool Function(String emoji) isEnabled;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: recentEmoji,
      builder: (context, recentEmoji, _) {
        final shown = recentEmoji
            .take(EmojiPreferences.recentEmojiShown)
            .toList();
        return GridView.builder(
          padding: _gridPadding,
          gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: _gridColumns,
            mainAxisSpacing: _gridSpacing,
            crossAxisSpacing: _gridSpacing,
          ),
          itemCount: shown.length,
          itemBuilder: (context, index) {
            final emoji = shown[index];
            return EmojiButton(
              emoji: emoji,
              enabled: isEnabled(emoji),
              onPressed: () => onSelected(emoji),
            );
          },
        );
      },
    );
  }
}

/// A picker emoji in [skinTone]; emoji with skin tones show all their
/// variants on a long press or right click, marked by a corner triangle.
class _CatalogEmojiButton extends StatelessWidget {
  const _CatalogEmojiButton({
    required this.entry,
    required this.skinTone,
    required this.isEnabled,
    required this.onSelected,
  });

  final CatalogEmoji entry;
  final EmojiSkinTone skinTone;
  final bool Function(String emoji) isEnabled;
  final ValueChanged<String> onSelected;

  Future<void> _showSkinTones(BuildContext context) async {
    final picked = await showSkinTonePicker(context, entry);
    if (picked != null && context.mounted) {
      onSelected(picked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final emoji = entry.withSkinTone(skinTone);
    final button = EmojiButton(
      emoji: emoji,
      enabled: isEnabled(emoji),
      onPressed: () => onSelected(emoji),
      onLongPress: entry.hasSkinToneVariants
          ? () => _showSkinTones(context)
          : null,
      onSecondaryTap: entry.hasSkinToneVariants
          ? () => _showSkinTones(context)
          : null,
    );
    return entry.hasSkinToneVariants ? _SkinToneMark(child: button) : button;
  }
}

/// Marks an emoji that has skin tone variants with a corner triangle.
class _SkinToneMark extends StatelessWidget {
  const _SkinToneMark({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        Positioned.fill(child: child),
        PositionedDirectional(
          end: 2,
          bottom: 2,
          child: IgnorePointer(
            child: CustomPaint(
              size: const Size.square(6),
              painter: _CornerMarkPainter(
                Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _CornerMarkPainter extends CustomPainter {
  const _CornerMarkPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(size.width, 0)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_CornerMarkPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Shows [entry] and its skin tone variants next to the widget of
/// [context], and returns the one picked.
Future<String?> showSkinTonePicker(BuildContext context, CatalogEmoji entry) {
  final box = context.findRenderObject()! as RenderBox;
  final topLeft = box.localToGlobal(Offset.zero);
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final anchor = topLeft & box.size;
  final variants = [entry.emoji, ...entry.skinToneVariants];
  // Two-person emoji have 25 variants, which read best as 5 rows of 5.
  final columns = variants.length > 6 ? 6 : variants.length;
  return showPopDialogMenu<String>(
    context: context,
    position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
    constraints: BoxConstraints.tightFor(width: columns * 44.0 + 16),
    padding: const EdgeInsets.all(8),
    items: [
      _PlainEntry(
        child: Semantics(
          label: context.l10n.emojiSkinTones,
          child: Wrap(
            children: [
              for (final variant in variants)
                Builder(
                  builder: (context) => EmojiButton(
                    emoji: variant,
                    size: 44,
                    onPressed: () => Navigator.of(context).pop(variant),
                  ),
                ),
            ],
          ),
        ),
      ),
    ],
  );
}

/// A menu entry that is just [child], for menus that hold a grid.
class _PlainEntry extends PopupMenuEntry<String> {
  const _PlainEntry({required this.child});

  final Widget child;

  @override
  double get height => 0;

  @override
  bool represents(String? value) => false;

  @override
  State<_PlainEntry> createState() => _PlainEntryState();
}

class _PlainEntryState extends State<_PlainEntry> {
  @override
  Widget build(BuildContext context) => widget.child;
}

/// A round button showing one emoji in the color emoji font.
class EmojiButton extends StatelessWidget {
  const EmojiButton({
    super.key,
    required this.emoji,
    required this.onPressed,
    this.onLongPress,
    this.onSecondaryTap,
    this.enabled = true,
    this.size = 40,
    this.tooltip,
  });

  final String emoji;
  final VoidCallback? onPressed;
  final VoidCallback? onLongPress;
  final VoidCallback? onSecondaryTap;
  final bool enabled;
  final double size;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final button = InkWell(
      customBorder: const CircleBorder(),
      onTap: enabled ? onPressed : null,
      onLongPress: onLongPress,
      onSecondaryTap: onSecondaryTap,
      child: AnimatedOpacity(
        duration: const Duration(milliseconds: 140),
        opacity: enabled ? 1 : 0.5,
        child: SizedBox.square(
          dimension: size,
          child: Center(child: EmojiGlyph(emoji, size: size * 0.55)),
        ),
      ),
    );
    final tooltip = this.tooltip;
    return tooltip == null ? button : Tooltip(message: tooltip, child: button);
  }
}

/// A single emoji in the color emoji font. Text fonts such as DejaVu Sans
/// draw some emoji outside the Basic Multilingual Plane in black and white,
/// and [EmojiText] leaves those to font fallback, which tries the text font
/// first.
class EmojiGlyph extends StatelessWidget {
  const EmojiGlyph(this.emoji, {super.key, required this.size});

  final String emoji;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Text(
      emoji,
      maxLines: 1,
      softWrap: false,
      style: TextStyle(fontFamily: AppFonts.of(context).emoji, fontSize: size),
    );
  }
}

/// Search results: the user's own emoji first, then picker emoji. When
/// nothing matches and the query itself is an emoji, offers to add it to
/// "My emoji".
class _EmojiSearchResults extends StatelessWidget {
  const _EmojiSearchResults({
    required this.query,
    required this.customEmoji,
    required this.skinTone,
    required this.isEnabled,
    required this.onSelected,
  });

  final String query;
  final CustomEmojiController? customEmoji;
  final EmojiSkinTone skinTone;
  final bool Function(String emoji) isEnabled;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final customEmoji = this.customEmoji;
    if (customEmoji == null) {
      return _buildResults(context, const []);
    }
    return ValueListenableBuilder(
      valueListenable: customEmoji,
      builder: (context, items, _) {
        final ranked = [
          for (final (index, item) in items.indexed)
            if (item.searchRank(query) case final rank?) (rank, index, item),
        ]..sort((a, b) => a.$1 != b.$1 ? a.$1 - b.$1 : a.$2 - b.$2);
        return _buildResults(context, [
          for (final (_, _, item) in ranked) item,
        ]);
      },
    );
  }

  Widget _buildResults(BuildContext context, List<CustomEmoji> mine) {
    final ownEmoji = {for (final item in mine) item.emoji};
    final results = [
      for (final item in mine)
        EmojiCatalog.entry(item.emoji) ?? CatalogEmoji(item.emoji),
      for (final entry in EmojiCatalog.search(query))
        if (!ownEmoji.contains(entry.emoji)) entry,
    ];
    if (results.isEmpty) {
      return _NoSearchResults(query: query, customEmoji: customEmoji);
    }
    return _EmojiGrid(
      emojis: results,
      skinTone: skinTone,
      isEnabled: isEnabled,
      onSelected: onSelected,
    );
  }
}

class _NoSearchResults extends StatelessWidget {
  const _NoSearchResults({required this.query, required this.customEmoji});

  final String query;
  final CustomEmojiController? customEmoji;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final customEmoji = this.customEmoji;
    final input = splitEmojiInput(query);
    final isEmojiQuery =
        input.isNotEmpty && input.every((part) => part.$2 != null);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.emojiSearchNoResults,
              style: textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (customEmoji != null && isEmojiQuery) ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                icon: const Icon(Icons.star_outline),
                label: Text(l10n.customEmojiAddToMine),
                onPressed: () => showAddCustomEmojiDialog(
                  context,
                  customEmoji,
                  initialText: query.trim(),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// The "My emoji" tab: the user's own emoji with an add tile, a menu per
/// emoji to pick a skin tone, remove, rename or move it to the front, and an
/// edit mode to remove and reorder by dragging. A removal can be undone in
/// place. Picker emoji that take skin tones are shown and picked in
/// [skinTone].
class CustomEmojiSection extends StatefulWidget {
  const CustomEmojiSection({
    super.key,
    required this.controller,
    required this.onSelected,
    this.isEnabled,
    this.skinTone = EmojiSkinTone.none,
  });

  final CustomEmojiController controller;
  final ValueChanged<String> onSelected;
  final bool Function(String emoji)? isEnabled;
  final EmojiSkinTone skinTone;

  @override
  State<CustomEmojiSection> createState() => _CustomEmojiSectionState();
}

class _CustomEmojiSectionState extends State<CustomEmojiSection> {
  var _isEditing = false;
  (int, CustomEmoji)? _lastRemoved;

  /// The order shown while an emoji is dragged, before it is dropped.
  List<CustomEmoji>? _dragOrder;
  String? _dragged;
  EdgeDraggingAutoScroller? _autoScroller;

  CustomEmojiController get _controller => widget.controller;

  @override
  void dispose() {
    _autoScroller?.stopAutoScroll();
    super.dispose();
  }

  String _shownEmoji(CustomEmoji item) =>
      EmojiCatalog.entry(item.emoji)?.withSkinTone(widget.skinTone) ??
      item.emoji;

  void _remove(String emoji) {
    final removed = _controller.remove(emoji);
    if (removed != null) {
      setState(() => _lastRemoved = removed);
    }
  }

  void _undoRemove() {
    final (index, item) = _lastRemoved!;
    _controller.insert(index, item);
    setState(() => _lastRemoved = null);
  }

  Future<void> _rename(CustomEmoji item) async {
    final label = await showDialog<String>(
      context: context,
      builder: (context) => _RenameCustomEmojiDialog(item: item),
    );
    if (label != null) {
      _controller.rename(item.emoji, label);
    }
  }

  Future<void> _showMenu(
    BuildContext tileContext,
    CustomEmoji item,
    Offset? pointer,
  ) async {
    final l10n = context.l10n;
    final box = tileContext.findRenderObject()! as RenderBox;
    final overlay =
        Overlay.of(tileContext).context.findRenderObject()! as RenderBox;
    final position = pointer != null
        ? RelativeRect.fromRect(pointer & Size.zero, Offset.zero & overlay.size)
        : RelativeRect.fromRect(
            box.localToGlobal(Offset.zero) & box.size,
            Offset.zero & overlay.size,
          );
    final entry = EmojiCatalog.entry(item.emoji);
    final action = await showPopDialogMenu<_CustomEmojiAction>(
      context: tileContext,
      position: position,
      items: [
        if (entry != null && entry.hasSkinToneVariants)
          PopDialogMenuItem(
            value: _CustomEmojiAction.skinTones,
            icon: Icons.back_hand_outlined,
            label: l10n.emojiSkinTones,
          ),
        PopDialogMenuItem(
          value: _CustomEmojiAction.moveToFront,
          icon: Icons.vertical_align_top,
          label: l10n.customEmojiMoveToFront,
          enabled: _controller.indexOf(item.emoji) > 0,
        ),
        PopDialogMenuItem(
          value: _CustomEmojiAction.rename,
          icon: Icons.edit_outlined,
          label: l10n.customEmojiRename,
        ),
        PopDialogMenuItem(
          value: _CustomEmojiAction.remove,
          icon: Icons.delete_outline,
          label: l10n.remove,
          destructive: true,
        ),
      ],
    );
    switch (action) {
      case _CustomEmojiAction.skinTones:
        if (entry != null && tileContext.mounted) {
          final picked = await showSkinTonePicker(tileContext, entry);
          if (picked != null) {
            widget.onSelected(picked);
          }
        }
      case _CustomEmojiAction.moveToFront:
        _controller.move(item.emoji, 0);
      case _CustomEmojiAction.rename:
        await _rename(item);
      case _CustomEmojiAction.remove:
        _remove(item.emoji);
      case null:
        break;
    }
  }

  void _startDrag(String emoji) {
    setState(() {
      _dragged = emoji;
      _dragOrder = [..._controller.value];
    });
  }

  void _dragOver(String target) {
    final order = _dragOrder;
    final dragged = _dragged;
    if (order == null || dragged == null || dragged == target) {
      return;
    }
    final from = order.indexWhere((item) => item.emoji == dragged);
    final to = order.indexWhere((item) => item.emoji == target);
    setState(() => order.insert(to, order.removeAt(from)));
  }

  /// Scrolls while the dragged emoji is near the top or bottom edge, so it
  /// can be moved past what is on screen.
  void _dragMoved(BuildContext tileContext, Offset globalPosition) {
    final scroller = _autoScroller ??= EdgeDraggingAutoScroller(
      Scrollable.of(tileContext),
      velocityScalar: 50,
    );
    scroller.startAutoScrollIfNecessary(
      Rect.fromCenter(
        center: globalPosition,
        width: 1,
        height: _autoScrollEdge * 2,
      ),
    );
  }

  void _endDrag() {
    _autoScroller?.stopAutoScroll();
    _autoScroller = null;
    final order = _dragOrder;
    final dragged = _dragged;
    if (order != null && dragged != null) {
      _controller.move(
        dragged,
        order.indexWhere((item) => item.emoji == dragged),
      );
    }
    setState(() {
      _dragOrder = null;
      _dragged = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder(
      valueListenable: _controller,
      builder: (context, items, _) {
        final isEditing = _isEditing && items.isNotEmpty;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _CustomEmojiHeader(
              count: items.length,
              isEditing: isEditing,
              onToggleEditing: items.isEmpty
                  ? null
                  : () => setState(() => _isEditing = !isEditing),
            ),
            if (_lastRemoved case (_, final removed))
              _UndoRemoveBar(
                emoji: removed.emoji,
                canUndo: !_controller.isFull,
                onUndo: _undoRemove,
                onDismiss: () => setState(() => _lastRemoved = null),
              ),
            Expanded(
              child: _buildGrid(context, _dragOrder ?? items, isEditing),
            ),
          ],
        );
      },
    );
  }

  Widget _buildGrid(
    BuildContext context,
    List<CustomEmoji> items,
    bool isEditing,
  ) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    final chinese = _usesChineseNames(context);
    final isFull = _controller.isFull;
    final hint = items.isEmpty
        ? l10n.customEmojiEmptyHint
        : isEditing
        ? l10n.customEmojiEditHint
        : isFull
        ? l10n.customEmojiFull(CustomEmojiController.maxCount)
        : null;
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: _gridPadding,
          sliver: SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: _gridColumns,
              mainAxisSpacing: _gridSpacing,
              crossAxisSpacing: _gridSpacing,
            ),
            itemCount: items.length + (isEditing ? 0 : 1),
            // Keeps the state of a dragged tile while the preview order moves
            // it to another index, or the drag would end with it.
            findChildIndexCallback: (key) {
              final index = items.indexWhere(
                (item) => ValueKey(item.emoji) == key,
              );
              return index < 0 ? null : index;
            },
            itemBuilder: (context, index) {
              if (index == items.length) {
                return _AddEmojiTile(
                  onTap: isFull
                      ? null
                      : () => showAddCustomEmojiDialog(context, _controller),
                );
              }
              final item = items[index];
              final name = item.displayName(chinese: chinese);
              final emoji = _shownEmoji(item);
              if (isEditing) {
                return _EditableEmojiTile(
                  key: ValueKey(item.emoji),
                  emoji: emoji,
                  isDragged: item.emoji == _dragged,
                  dragsImmediately: _dragsImmediately(context),
                  onRemove: () => _remove(item.emoji),
                  onDragStarted: () => _startDrag(item.emoji),
                  onDragMoved: _dragMoved,
                  onDragOver: () => _dragOver(item.emoji),
                  onDragEnd: _endDrag,
                );
              }
              final hasSkinTones =
                  EmojiCatalog.entry(item.emoji)?.hasSkinToneVariants ?? false;
              final tile = Builder(
                builder: (tileContext) => GestureDetector(
                  onSecondaryTapUp: (details) =>
                      _showMenu(tileContext, item, details.globalPosition),
                  child: EmojiButton(
                    emoji: emoji,
                    tooltip: name,
                    enabled: widget.isEnabled?.call(emoji) ?? true,
                    onPressed: () => widget.onSelected(emoji),
                    onLongPress: () => _showMenu(tileContext, item, null),
                  ),
                ),
              );
              return hasSkinTones ? _SkinToneMark(child: tile) : tile;
            },
          ),
        ),
        if (hint != null)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            sliver: SliverToBoxAdapter(
              child: Text(
                hint,
                textAlign: TextAlign.center,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
      ],
    );
  }
}

enum _CustomEmojiAction { skinTones, moveToFront, rename, remove }

class _CustomEmojiHeader extends StatelessWidget {
  const _CustomEmojiHeader({
    required this.count,
    required this.isEditing,
    required this.onToggleEditing,
  });

  final int count;
  final bool isEditing;
  final VoidCallback? onToggleEditing;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final textTheme = Theme.of(context).textTheme;
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.customEmojiTitle,
              style: textTheme.titleSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (count > 0)
            Text(
              '$count/${CustomEmojiController.maxCount}',
              style: textTheme.labelSmall?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
          if (onToggleEditing != null)
            TextButton(
              onPressed: onToggleEditing,
              child: Text(isEditing ? l10n.done : l10n.edit),
            ),
        ],
      ),
    );
  }
}

class _UndoRemoveBar extends StatelessWidget {
  const _UndoRemoveBar({
    required this.emoji,
    required this.canUndo,
    required this.onUndo,
    required this.onDismiss,
  });

  final String emoji;
  final bool canUndo;
  final VoidCallback onUndo;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
      child: Material(
        color: colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(16, 2, 4, 2),
          child: Row(
            children: [
              Expanded(
                child: EmojiText(
                  l10n.customEmojiRemoved(emoji),
                  style: TextStyle(color: colorScheme.onSecondaryContainer),
                ),
              ),
              TextButton(
                onPressed: canUndo ? onUndo : null,
                child: Text(l10n.customEmojiUndo),
              ),
              IconButton(
                tooltip: l10n.close,
                iconSize: 18,
                icon: const Icon(Icons.close),
                color: colorScheme.onSecondaryContainer,
                onPressed: onDismiss,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A "My emoji" tile in edit mode: a remove badge, and dragging it onto
/// another tile moves it there.
class _EditableEmojiTile extends StatefulWidget {
  const _EditableEmojiTile({
    super.key,
    required this.emoji,
    required this.isDragged,
    required this.dragsImmediately,
    required this.onRemove,
    required this.onDragStarted,
    required this.onDragMoved,
    required this.onDragOver,
    required this.onDragEnd,
  });

  final String emoji;
  final bool isDragged;
  final bool dragsImmediately;
  final VoidCallback onRemove;
  final VoidCallback onDragStarted;
  final void Function(BuildContext context, Offset globalPosition) onDragMoved;
  final VoidCallback onDragOver;
  final VoidCallback onDragEnd;

  @override
  State<_EditableEmojiTile> createState() => _EditableEmojiTileState();
}

class _EditableEmojiTileState extends State<_EditableEmojiTile>
    with AutomaticKeepAliveClientMixin {
  // A drag only reports its moves and end to a mounted Draggable, so the
  // dragged tile must survive being scrolled out of the grid's cache.
  @override
  bool get wantKeepAlive => widget.isDragged;

  @override
  void didUpdateWidget(_EditableEmojiTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isDragged != widget.isDragged) {
      updateKeepAlive();
    }
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final emoji = widget.emoji;
    final isDragged = widget.isDragged;
    final onDragStarted = widget.onDragStarted;
    final onDragEnd = widget.onDragEnd;
    void onDragUpdate(DragUpdateDetails details) =>
        widget.onDragMoved(context, details.globalPosition);
    final face = SizedBox.square(
      dimension: 40,
      child: Center(child: EmojiGlyph(emoji, size: 22)),
    );
    final feedback = Material(
      color: colorScheme.surfaceContainerHighest,
      shape: const CircleBorder(),
      elevation: 3,
      child: face,
    );
    final placeholder = Opacity(opacity: 0.3, child: face);
    final draggable = widget.dragsImmediately
        ? Draggable<String>(
            data: emoji,
            feedback: feedback,
            childWhenDragging: placeholder,
            onDragStarted: onDragStarted,
            onDragUpdate: onDragUpdate,
            onDragEnd: (_) => onDragEnd(),
            child: isDragged ? placeholder : face,
          )
        : LongPressDraggable<String>(
            data: emoji,
            feedback: feedback,
            childWhenDragging: placeholder,
            onDragStarted: onDragStarted,
            onDragUpdate: onDragUpdate,
            onDragEnd: (_) => onDragEnd(),
            child: isDragged ? placeholder : face,
          );
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) {
        widget.onDragOver();
        return true;
      },
      builder: (context, _, _) => Stack(
        clipBehavior: Clip.none,
        children: [
          Positioned.fill(
            child: MouseRegion(
              cursor: SystemMouseCursors.grab,
              child: draggable,
            ),
          ),
          PositionedDirectional(
            top: -6,
            end: -6,
            child: Material(
              color: colorScheme.error,
              shape: const CircleBorder(),
              child: InkWell(
                customBorder: const CircleBorder(),
                onTap: widget.onRemove,
                child: Tooltip(
                  message: l10n.remove,
                  child: Icon(
                    Icons.close,
                    size: 14,
                    color: colorScheme.onError,
                    semanticLabel: l10n.remove,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AddEmojiTile extends StatelessWidget {
  const _AddEmojiTile({required this.onTap});

  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final enabled = onTap != null;
    final color = enabled
        ? colorScheme.onSurfaceVariant
        : colorScheme.onSurface.withValues(alpha: 0.38);
    return Tooltip(
      message: context.l10n.customEmojiAdd,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onTap,
        child: CustomPaint(
          painter: _DashedBorderPainter(color: colorScheme.outline),
          child: Center(
            child: Icon(
              Icons.add,
              color: color,
              semanticLabel: context.l10n.customEmojiAdd,
            ),
          ),
        ),
      ),
    );
  }
}

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    const dash = 4.0;
    const gap = 3.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;
    final border = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(1),
          const Radius.circular(12),
        ),
      );
    for (final metric in border.computeMetrics()) {
      for (var start = 0.0; start < metric.length; start += dash + gap) {
        canvas.drawPath(metric.extractPath(start, start + dash), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorderPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Lets the user type or paste emoji and adds the recognized ones to
/// [controller]. Returns whether anything was added.
Future<bool> showAddCustomEmojiDialog(
  BuildContext context,
  CustomEmojiController controller, {
  String initialText = '',
}) async {
  final added = await showDialog<bool>(
    context: context,
    builder: (context) =>
        _AddCustomEmojiDialog(controller: controller, initialText: initialText),
  );
  return added ?? false;
}

/// One recognized part of the add dialog's input.
@visibleForTesting
enum CustomEmojiInputStatus { addable, alreadyAdded, notEmoji }

/// Splits [text] into chips for the add dialog: each emoji on its own, and
/// words of other text together. Repeated emoji are listed once.
@visibleForTesting
List<(String, CustomEmojiInputStatus)> recognizeCustomEmojiInput(
  String text,
  bool Function(String emoji) isAdded,
) {
  final parts = <(String, CustomEmojiInputStatus)>[];
  final seen = <String>{};
  var pendingText = '';
  void flushText() {
    if (pendingText.isNotEmpty) {
      parts.add((pendingText, CustomEmojiInputStatus.notEmoji));
      pendingText = '';
    }
  }

  for (final rawCluster in text.characters) {
    // Skin tone modifiers extend the cluster before them, even a space.
    final cluster = rawCluster.trim();
    if (cluster != rawCluster) {
      flushText();
    }
    if (cluster.isEmpty) {
      continue;
    }
    final emoji = EmojiCatalog.qualify(cluster);
    if (emoji == null) {
      pendingText += cluster;
      continue;
    }
    flushText();
    if (seen.add(emoji)) {
      parts.add((
        emoji,
        isAdded(emoji)
            ? CustomEmojiInputStatus.alreadyAdded
            : CustomEmojiInputStatus.addable,
      ));
    }
  }
  flushText();
  return parts;
}

class _AddCustomEmojiDialog extends StatefulWidget {
  const _AddCustomEmojiDialog({
    required this.controller,
    required this.initialText,
  });

  final CustomEmojiController controller;
  final String initialText;

  @override
  State<_AddCustomEmojiDialog> createState() => _AddCustomEmojiDialogState();
}

class _AddCustomEmojiDialogState extends State<_AddCustomEmojiDialog> {
  late final _emojiController = TextEditingController(text: widget.initialText);
  final _labelController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _emojiController.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _emojiController.dispose();
    _labelController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final parts = recognizeCustomEmojiInput(
      _emojiController.text,
      widget.controller.contains,
    );
    final addable = [
      for (final (emoji, status) in parts)
        if (status == CustomEmojiInputStatus.addable) emoji,
    ];
    final remaining = widget.controller.remaining;
    final fits = addable.length <= remaining;
    final single = addable.length == 1 ? addable.single : null;
    final cldrName = single == null
        ? null
        : EmojiCatalog.annotation(
            single,
            chinese: _usesChineseNames(context),
          )?.name;

    return AlertDialog(
      title: Text(l10n.customEmojiAdd),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _emojiController,
              autofocus: true,
              decoration: InputDecoration(hintText: l10n.customEmojiInputHint),
            ),
            if (parts.isNotEmpty) ...[
              const SizedBox(height: 12),
              Flexible(child: _InputPreview(parts: parts)),
            ],
            if (!fits) ...[
              const SizedBox(height: 12),
              Text(
                l10n.customEmojiTooMany(
                  remaining,
                  CustomEmojiController.maxCount,
                ),
                style: TextStyle(color: colorScheme.error),
              ),
            ],
            if (single != null) ...[
              const SizedBox(height: 12),
              TextField(
                controller: _labelController,
                decoration: InputDecoration(
                  labelText: l10n.customEmojiLabelHint,
                  hintText: cldrName,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: addable.isEmpty || !fits
              ? null
              : () {
                  final label = single == null ? null : _labelController.text;
                  final added = widget.controller.add([
                    for (final emoji in addable)
                      CustomEmoji(
                        emoji,
                        label: CustomEmoji.normalizeLabel(label),
                      ),
                  ]);
                  Navigator.of(context).pop(added);
                },
          child: Text(l10n.customEmojiAddButton),
        ),
      ],
    );
  }
}

/// The chips of the add dialog's input. Many pasted emoji scroll here, so
/// the input, the notes after it and the actions stay in view.
class _InputPreview extends StatefulWidget {
  const _InputPreview({required this.parts});

  final List<(String, CustomEmojiInputStatus)> parts;

  @override
  State<_InputPreview> createState() => _InputPreviewState();
}

class _InputPreviewState extends State<_InputPreview> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 160),
      child: Scrollbar(
        controller: _scrollController,
        child: SingleChildScrollView(
          controller: _scrollController,
          child: Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final (text, status) in widget.parts)
                _InputChip(text: text, status: status),
            ],
          ),
        ),
      ),
    );
  }
}

class _InputChip extends StatelessWidget {
  const _InputChip({required this.text, required this.status});

  final String text;
  final CustomEmojiInputStatus status;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final (background, foreground, note) = switch (status) {
      CustomEmojiInputStatus.addable => (
        colorScheme.secondaryContainer,
        colorScheme.onSecondaryContainer,
        null,
      ),
      CustomEmojiInputStatus.alreadyAdded => (
        colorScheme.surfaceContainerHighest,
        colorScheme.onSurfaceVariant,
        l10n.customEmojiAlreadyAdded,
      ),
      CustomEmojiInputStatus.notEmoji => (
        colorScheme.errorContainer,
        colorScheme.onErrorContainer,
        l10n.customEmojiNotEmoji,
      ),
    };
    return DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(8),
        border: status == CustomEmojiInputStatus.notEmoji
            ? Border.all(color: colorScheme.error)
            : null,
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (status == CustomEmojiInputStatus.notEmoji) ...[
              Icon(Icons.error_outline, size: 16, color: foreground),
              const SizedBox(width: 4),
            ],
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 160),
              child: status == CustomEmojiInputStatus.notEmoji
                  ? EmojiText(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: foreground),
                    )
                  : EmojiGlyph(text, size: 20),
            ),
            if (note != null) ...[
              const SizedBox(width: 6),
              Text(
                note,
                style: Theme.of(context).textTheme.labelSmall
                    ?.copyWith(color: foreground),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _RenameCustomEmojiDialog extends StatefulWidget {
  const _RenameCustomEmojiDialog({required this.item});

  final CustomEmoji item;

  @override
  State<_RenameCustomEmojiDialog> createState() =>
      _RenameCustomEmojiDialogState();
}

class _RenameCustomEmojiDialogState extends State<_RenameCustomEmojiDialog> {
  late final _controller = TextEditingController(text: widget.item.label);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final cldrName = EmojiCatalog.annotation(
      widget.item.emoji,
      chinese: _usesChineseNames(context),
    )?.name;
    void save() => Navigator.of(context).pop(_controller.text);
    return AlertDialog(
      title: Row(
        children: [
          EmojiGlyph(widget.item.emoji, size: 24),
          const SizedBox(width: 12),
          Expanded(child: Text(l10n.customEmojiRename)),
        ],
      ),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(
          labelText: l10n.customEmojiLabelHint,
          hintText: cldrName,
        ),
        onSubmitted: (_) => save(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(onPressed: save, child: Text(l10n.save)),
      ],
    );
  }
}
