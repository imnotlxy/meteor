import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';

/// Placeholder for a page or list with nothing to show: empty, no matches, or
/// a failed load. Scrolls when the space is too short for its content.
class StatusView extends StatelessWidget {
  const StatusView({
    required this.icon,
    this.title,
    this.message,
    this.action,
    super.key,
  }) : assert(title != null || message != null),
       isError = false,
       onRetry = null,
       secondaryAction = null;

  /// A failed load, with a retry button when [onRetry] is given, and
  /// [secondaryAction] beside it as another way out.
  const StatusView.error({
    required String this.message,
    this.title,
    this.icon = Icons.error_outline_rounded,
    this.onRetry,
    this.secondaryAction,
    super.key,
  }) : isError = true,
       action = null;

  static const iconSize = 48.0;

  final IconData icon;
  final String? title;
  final String? message;
  final Widget? action;
  final VoidCallback? onRetry;
  final Widget? secondaryAction;
  final bool isError;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final title = this.title;
    final message = this.message;
    final onRetry = this.onRetry;
    final secondaryAction = this.secondaryAction;
    final action =
        this.action ??
        (onRetry == null
            ? null
            : FilledButton.icon(
                onPressed: onRetry,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(context.l10n.retry),
              ));

    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: iconSize,
              color: isError ? colorScheme.error : colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 16),
            if (title != null)
              Text(
                title,
                textAlign: TextAlign.center,
                style: textTheme.titleMedium,
              ),
            if (title != null && message != null) const SizedBox(height: 8),
            if (message != null)
              Text(
                message,
                textAlign: TextAlign.center,
                style: textTheme.bodyMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            if (action != null || secondaryAction != null) ...[
              const SizedBox(height: 16),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 8,
                children: [?action, ?secondaryAction],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
