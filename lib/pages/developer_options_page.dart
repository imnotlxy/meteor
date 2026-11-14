import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/unsaved_settings_notice.dart';

/// Settings for those who work on Meteor or debug it, shown only once turned
/// on from "About".
class DeveloperOptionsPage extends StatelessWidget {
  const DeveloperOptionsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = AppSettingsScope.of(context);
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsDeveloperOptions)),
      bottomNavigationBar: const UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.developer_mode_outlined),
                title: Text(l10n.settingsDeveloperOptionsSwitch),
                subtitle: Text(l10n.settingsDeveloperOptionsSwitchDescription),
                value: settings.developerOptionsEnabled,
                onChanged: (value) {
                  unawaited(
                    saveSetting(
                      () => settings.setDeveloperOptionsEnabled(value),
                    ),
                  );
                  if (!value) {
                    Navigator.of(context).pop();
                  }
                },
              ),
            ],
          ),
          SettingsGroup(
            children: [
              SwitchListTile(
                secondary: const Icon(Icons.bug_report_outlined),
                title: Text(l10n.settingsShowMoreErrorMessages),
                subtitle: Text(l10n.settingsShowMoreErrorMessagesDescription),
                value: settings.showMoreErrorMessages,
                onChanged: (value) =>
                    saveSetting(() => settings.setShowMoreErrorMessages(value)),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
