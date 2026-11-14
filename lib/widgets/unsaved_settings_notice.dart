import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/inline_error.dart';

/// Saves a change made on a settings page. The page shows the change whether
/// or not the write worked; [UnsavedSettingsNotice] tells when it did not.
Future<void> saveSetting(Future<void> Function() save) async {
  try {
    await save();
  } on Object {
    return;
  }
}

/// Stays below the settings for as long as what they show is only in memory,
/// which is until a write of the settings works.
class UnsavedSettingsNotice extends StatelessWidget {
  const UnsavedSettingsNotice({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    if (!settings.hasUnsavedChanges) {
      return const SizedBox.shrink();
    }
    final l10n = context.l10n;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: InlineError(l10n.settingsChangesNotSaved),
              ),
            ),
            TextButton(
              onPressed: () => saveSetting(settings.saveAgain),
              child: Text(l10n.retry),
            ),
          ],
        ),
      ),
    );
  }
}
