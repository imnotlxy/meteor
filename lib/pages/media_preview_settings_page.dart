import 'package:material_ui/material_ui.dart';
import 'package:meteor/pages/media_preview_settings_model.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/settings_status.dart';
import 'package:meteor/services/account_scope.dart';

/// The account's MSC4278 media preview settings: when others' images and
/// videos show without a tap, and whether invites show avatars. They live in
/// account data, so a change from another client shows here as it syncs.
class MediaPreviewSettingsPage extends StatefulWidget {
  @visibleForTesting
  final MediaPreviewPolicy? policy;

  const MediaPreviewSettingsPage({super.key, this.policy});

  @override
  State<MediaPreviewSettingsPage> createState() =>
      _MediaPreviewSettingsPageState();
}

class _MediaPreviewSettingsPageState extends State<MediaPreviewSettingsPage>
    with AccountScoped {
  late final MediaPreviewSettingsModel _model;

  @override
  void initState() {
    super.initState();
    _model = MediaPreviewSettingsModel(widget.policy ?? account.mediaPreviews)
      ..addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _model.dispose();
    super.dispose();
  }

  String? _errorOf(MediaPreviewSetting setting) =>
      switch (_model.failureOf(setting)) {
        final failure? => hubErrorMessage(
          context.l10n,
          context.l10n.mediaPreviewSaveFailed,
          failure,
        ),
        null => null,
      };

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.mediaPreviewSettingsTitle)),
      body: LoadingTransition(child: _buildSettings(context, _model.config)),
    );
  }

  Widget _buildSettings(BuildContext context, MediaPreviewConfig? config) {
    final l10n = context.l10n;
    if (config == null) {
      return const DelayedProgressIndicator();
    }
    return SettingsListView(
      children: [
        _PreviewModeGroup(
          mode: _model.mode!,
          isSaving: _model.saving.contains(MediaPreviewSetting.previews),
          error: _errorOf(MediaPreviewSetting.previews),
          onChanged: _model.chooseMode,
        ),
        SettingsGroup(
          title: l10n.mediaPreviewInvitesGroup,
          children: [
            SwitchListTile(
              secondary: _model.saving.contains(MediaPreviewSetting.invites)
                  ? const SettingsSavingIndicator()
                  : const Icon(Icons.no_photography_outlined),
              title: Text(l10n.mediaPreviewHideInviteAvatars),
              subtitle: Text(l10n.mediaPreviewHideInviteAvatarsHelp),
              value: _model.hidesInviteAvatars!,
              onChanged: _model.saving.contains(MediaPreviewSetting.invites)
                  ? null
                  : _model.chooseHidesInviteAvatars,
            ),
            if (_errorOf(MediaPreviewSetting.invites) case final error?)
              SettingsGroupError(error),
          ],
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
          child: Text(
            l10n.mediaPreviewOwnNote,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ],
    );
  }
}

class _PreviewModeGroup extends StatelessWidget {
  final MediaPreviewMode mode;
  final bool isSaving;
  final String? error;
  final ValueChanged<MediaPreviewMode> onChanged;

  const _PreviewModeGroup({
    required this.mode,
    required this.isSaving,
    required this.error,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final options = [
      (
        MediaPreviewMode.on,
        l10n.mediaPreviewAlways,
        l10n.mediaPreviewAlwaysHelp,
      ),
      (
        MediaPreviewMode.private,
        l10n.mediaPreviewPrivate,
        l10n.mediaPreviewPrivateHelp,
      ),
      (
        MediaPreviewMode.off,
        l10n.mediaPreviewNever,
        l10n.mediaPreviewNeverHelp,
      ),
    ];
    return SettingsGroup(
      title: l10n.mediaPreviewShowGroup,
      children: [
        RadioGroup<MediaPreviewMode>(
          groupValue: mode,
          onChanged: (value) {
            if (value != null && value != mode && !isSaving) onChanged(value);
          },
          child: Column(
            children: [
              for (final (option, title, help) in options)
                RadioListTile<MediaPreviewMode>(
                  value: option,
                  enabled: !isSaving,
                  title: Text(title),
                  subtitle: Text(help),
                  secondary: isSaving && option == mode
                      ? const SettingsSavingIndicator()
                      : null,
                ),
            ],
          ),
        ),
        if (error case final error?) SettingsGroupError(error),
      ],
    );
  }
}
