import 'package:material_ui/material_ui.dart';

/// Scrollable body for settings-style pages: content is centered and capped
/// in width so grouped cards stay readable on wide desktop windows.
class SettingsListView extends StatelessWidget {
  const SettingsListView({required this.children, super.key});

  static const maxContentWidth = 720.0;

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
      children: [
        for (final child in children)
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: maxContentWidth),
              child: child,
            ),
          ),
      ],
    );
  }
}

/// A titled group of settings rows drawn on one tonal rounded container.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({this.title, required this.children, super.key});

  final String? title;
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
          if (title != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                title,
                style: Theme.of(context).textTheme.labelLarge
                    ?.copyWith(color: colorScheme.primary),
              ),
            ),
          Material(
            color: colorScheme.surfaceContainer,
            clipBehavior: Clip.antiAlias,
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(Radius.circular(20)),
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
