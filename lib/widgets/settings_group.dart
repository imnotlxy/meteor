import 'package:material_ui/material_ui.dart';

/// Scrollable body for settings-style pages: content is centered and capped
/// in width so grouped cards stay readable on wide desktop windows.
class SettingsListView extends StatelessWidget {
  const SettingsListView({required this.children, super.key});

  static const maxContentWidth = 720.0;
  static const _padding = EdgeInsets.fromLTRB(16, 8, 16, 24);

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: _padding,
      children: [for (final child in children) _CappedWidth(child: child)],
    );
  }
}

/// [SettingsListView] for pages built from [SliverSettingsGroup]s.
class SettingsSliverView extends StatelessWidget {
  const SettingsSliverView({required this.slivers, super.key});

  final List<Widget> slivers;

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: SettingsListView._padding,
          sliver: SliverMainAxisGroup(slivers: slivers),
        ),
      ],
    );
  }
}

class _CappedWidth extends StatelessWidget {
  const _CappedWidth({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: SettingsListView.maxContentWidth,
        ),
        child: SizedBox(width: double.infinity, child: child),
      ),
    );
  }
}

const _cornerRadius = Radius.circular(20);

/// A titled group of settings rows drawn on one tonal rounded container.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({
    this.title,
    this.titleColor,
    required this.children,
    super.key,
  });

  final String? title;

  /// Replaces the primary color, as for a group of destructive actions.
  final Color? titleColor;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final title = this.title;

    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null) _GroupTitle(title, color: titleColor),
          Material(
            color: colorScheme.surfaceContainer,
            clipBehavior: Clip.antiAlias,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(_cornerRadius),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: children,
            ),
          ),
        ],
      ),
    );
  }
}

/// [SettingsGroup] for a list that can grow long, such as the devices of an
/// account: rows are built as they scroll into view, and the first and last
/// round off so that together they look like one container.
class SliverSettingsGroup extends StatelessWidget {
  const SliverSettingsGroup({
    required this.title,
    required this.itemCount,
    required this.itemBuilder,
    super.key,
  });

  final String title;
  final int itemCount;
  final NullableIndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.surfaceContainer;

    return SliverPadding(
      padding: const EdgeInsets.only(top: 16),
      sliver: SliverList.builder(
        itemCount: itemCount + 1,
        itemBuilder: (context, index) {
          if (index == 0) {
            return _CappedWidth(child: _GroupTitle(title));
          }
          final row = index - 1;
          return _CappedWidth(
            child: Material(
              color: color,
              clipBehavior: Clip.antiAlias,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.vertical(
                  top: row == 0 ? _cornerRadius : Radius.zero,
                  bottom: row == itemCount - 1 ? _cornerRadius : Radius.zero,
                ),
              ),
              child: itemBuilder(context, row),
            ),
          );
        },
      ),
    );
  }
}

class _GroupTitle extends StatelessWidget {
  const _GroupTitle(this.title, {this.color});

  final String title;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: color ?? theme.colorScheme.primary,
        ),
      ),
    );
  }
}
