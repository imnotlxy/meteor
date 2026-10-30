import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/hub.dart';

/// Shown above search results when the room or user directory search failed,
/// so a failure is never mistaken for "nothing found". Searching happens as
/// the user types, so this stays in the page instead of a snackbar; the raw
/// error is only shown with "Show more error messages" on.
class DirectorySearchError extends StatelessWidget {
  final HubException error;
  final VoidCallback onRetry;

  const DirectorySearchError({
    super.key,
    required this.error,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final l10n = context.l10n;
    final showDetails =
        AppSettingsScope.maybeOf(context)?.showMoreErrorMessages ?? false;
    final textStyle = textTheme.bodyMedium?.copyWith(
      color: colorScheme.onErrorContainer,
    );

    return Card.filled(
      margin: EdgeInsets.zero,
      color: colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(Icons.error_outline, color: colorScheme.onErrorContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    hubErrorMessage(l10n, l10n.directorySearchFailed, error),
                    style: textStyle,
                  ),
                  if (showDetails)
                    Text(
                      error.details,
                      style: textTheme.bodySmall?.copyWith(
                        color: colorScheme.onErrorContainer,
                      ),
                    ),
                ],
              ),
            ),
            TextButton(onPressed: onRetry, child: Text(l10n.retry)),
          ],
        ),
      ),
    );
  }
}
