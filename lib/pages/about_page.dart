import 'dart:async';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/developer_options_page.dart';
import 'package:meteor/pages/licenses_page.dart';
import 'package:meteor/pages/privacy_policy_page.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/unsaved_settings_notice.dart';
import 'package:package_info_plus/package_info_plus.dart';

/// How many taps on the version turn on the developer options.
@visibleForTesting
const developerOptionsTaps = 7;

/// The app's name and version, and the way to its privacy policy and to the
/// licenses of what it is made of. Like in Element X, a run of taps on the
/// version turns on the developer options, which then show up below it and on
/// the settings page.
class AboutPage extends StatefulWidget {
  const AboutPage({super.key});

  @override
  State<AboutPage> createState() => _AboutPageState();
}

class _AboutPageState extends State<AboutPage> {
  late final Future<PackageInfo> _packageInfo = PackageInfo.fromPlatform();
  int _versionTaps = 0;

  void _countVersionTap() {
    final settings = AppSettingsScope.maybeRead(context);
    if (settings == null || settings.developerOptionsEnabled) return;
    _versionTaps++;
    if (_versionTaps >= developerOptionsTaps) {
      _versionTaps = 0;
      unawaited(saveSetting(() => settings.setDeveloperOptionsEnabled(true)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final developerOptionsEnabled = AppSettingsScope.of(context)
        .developerOptionsEnabled;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.settingsAbout)),
      bottomNavigationBar: const UnsavedSettingsNotice(),
      body: SettingsListView(
        children: [
          const _AppName(),
          SettingsGroup(
            children: [
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: Text(l10n.aboutVersion),
                subtitle: FutureBuilder(
                  future: _packageInfo,
                  builder: (context, snapshot) =>
                      Text(_versionText(snapshot.data)),
                ),
                onTap: _countVersionTap,
              ),
              ListTile(
                leading: const Icon(Icons.description_outlined),
                title: Text(l10n.aboutLicenses),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(builder: (_) => const LicensesPage()),
                  );
                },
              ),
              ListTile(
                leading: const Icon(Icons.privacy_tip_outlined),
                title: Text(l10n.aboutPrivacyPolicy),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  Navigator.of(context).push(
                    MaterialPageRoute(
                      builder: (_) => const PrivacyPolicyPage(),
                    ),
                  );
                },
              ),
              if (developerOptionsEnabled)
                ListTile(
                  leading: const Icon(Icons.developer_mode_outlined),
                  title: Text(l10n.settingsDeveloperOptions),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Navigator.of(context).push(
                      MaterialPageRoute(
                        builder: (_) => const DeveloperOptionsPage(),
                      ),
                    );
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}

String _versionText(PackageInfo? info) => switch (info) {
  null => '',
  PackageInfo(:final version, buildNumber: '') => version,
  PackageInfo(:final version, :final buildNumber) => '$version ($buildNumber)',
};

class _AppName extends StatelessWidget {
  const _AppName();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        children: [
          ExcludeSemantics(
            child: SvgPicture.asset(
              'assets/icon/monochrome.svg',
              width: 120,
              height: 120,
              colorFilter: ColorFilter.mode(
                theme.colorScheme.primary,
                BlendMode.srcIn,
              ),
            ),
          ),
          Text('Meteor', style: theme.textTheme.headlineSmall),
        ],
      ),
    );
  }
}
