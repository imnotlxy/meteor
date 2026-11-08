import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/settings_status.dart';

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

enum _Group { previews, invites }

class _MediaPreviewSettingsPageState extends State<MediaPreviewSettingsPage> {
  MediaPreviewPolicy get _policy =>
      widget.policy ?? MediaPreviewPolicy.instance;

  final Map<_Group, String> _errors = {};
  final Set<_Group> _saving = {};

  /// What the user chose, shown from the tap until sync brings the change
  /// back, so that the choice does not jump back meanwhile.
  MediaPreviewMode? _chosenMode;
  bool? _chosenHidesAvatars;

  @override
  void initState() {
    super.initState();
    _policy.config.addListener(_settleChoices);
    if (_policy.config.value == null) {
      _policy.reload();
    }
  }

  @override
  void dispose() {
    _policy.config.removeListener(_settleChoices);
    super.dispose();
  }

  void _settleChoices() {
    final config = _policy.config.value;
    if (config == null) return;
    setState(() {
      if (config.mediaPreviews == _chosenMode) _chosenMode = null;
      if (config.hidesInviteAvatars == _chosenHidesAvatars) {
        _chosenHidesAvatars = null;
      }
    });
  }

  Future<void> _apply(
    _Group group,
    String failedAction,
    Future<void> Function() change,
  ) async {
    setState(() {
      _errors.remove(group);
      _saving.add(group);
    });
    HubException? failure;
    try {
      await change();
    } on HubException catch (error) {
      failure = error;
    }
    if (!mounted) return;
    setState(() {
      _saving.remove(group);
      if (failure == null) return;
      switch (group) {
        case _Group.previews:
          _chosenMode = null;
        case _Group.invites:
          _chosenHidesAvatars = null;
      }
      if (failure.code != HubErrorCode.sessionEnded) {
        _errors[group] = hubErrorMessage(context.l10n, failedAction, failure);
      }
    });
  }

  void _chooseMode(MediaPreviewMode mode) {
    if (_saving.contains(_Group.previews)) return;
    _chosenMode = mode;
    _apply(
      _Group.previews,
      context.l10n.mediaPreviewSaveFailed,
      () => _policy.setMediaPreviews(mode),
    );
  }

  void _chooseHidesAvatars(bool hides) {
    if (_saving.contains(_Group.invites)) return;
    _chosenHidesAvatars = hides;
    _apply(
      _Group.invites,
      context.l10n.mediaPreviewSaveFailed,
      () => _policy.setHidesInviteAvatars(hides),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: AppBar(title: Text(l10n.mediaPreviewSettingsTitle)),
      body: ValueListenableBuilder<MediaPreviewConfig?>(
        valueListenable: _policy.config,
        builder: (context, config, _) {
          if (config == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return SettingsListView(
            children: [
              _PreviewModeGroup(
                mode: _chosenMode ?? config.mediaPreviews,
                isSaving: _saving.contains(_Group.previews),
                error: _errors[_Group.previews],
                onChanged: _chooseMode,
              ),
              SettingsGroup(
                title: l10n.mediaPreviewInvitesGroup,
                children: [
                  SwitchListTile(
                    secondary: _saving.contains(_Group.invites)
                        ? const SettingsSavingIndicator()
                        : const Icon(Icons.no_photography_outlined),
                    title: Text(l10n.mediaPreviewHideInviteAvatars),
                    subtitle: Text(l10n.mediaPreviewHideInviteAvatarsHelp),
                    value: _chosenHidesAvatars ?? config.hidesInviteAvatars,
                    onChanged: _saving.contains(_Group.invites)
                        ? null
                        : _chooseHidesAvatars,
                  ),
                  if (_errors[_Group.invites] case final error?)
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
        },
      ),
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
