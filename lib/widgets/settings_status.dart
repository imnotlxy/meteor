/// Shared states of room settings pages built from [SettingsGroup]s: a
/// notice that the user may not change them, a row being saved, a failure
/// under a group, and a page that could not load.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/inline_error.dart';

/// Shown above the groups when the user's power level allows no change.
class SettingsReadOnlyNotice extends StatelessWidget {
  final String message;

  const SettingsReadOnlyNotice(this.message, {super.key});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Material(
        color: colorScheme.secondaryContainer,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20)),
        ),
        child: ListTile(
          leading: Icon(
            Icons.lock_person_outlined,
            color: colorScheme.onSecondaryContainer,
          ),
          title: Text(message),
          textColor: colorScheme.onSecondaryContainer,
        ),
      ),
    );
  }
}

/// A spinner in place of a row's icon while its group is being saved.
class SettingsSavingIndicator extends StatelessWidget {
  const SettingsSavingIndicator({super.key});

  @override
  Widget build(BuildContext context) {
    return const SizedBox.square(
      dimension: 20,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
  }
}

/// Why the last change to a group failed, at the bottom of the group.
class SettingsGroupError extends StatelessWidget {
  final String message;

  const SettingsGroupError(this.message, {super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
      child: InlineError(message),
    );
  }
}

class SettingsLoadFailure extends StatelessWidget {
  final String message;
  final VoidCallback onRetry;

  const SettingsLoadFailure({
    super.key,
    required this.message,
    required this.onRetry,
  });

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              message,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh),
              label: Text(context.l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}
