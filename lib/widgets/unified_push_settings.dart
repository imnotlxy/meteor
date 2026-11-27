import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/push/unified_push/unified_push_provider.dart';
import 'package:meteor_unifiedpush/meteor_unifiedpush.dart';

/// The distributor part of the push settings while UnifiedPush is the push
/// service: which distributor delivers, the choice among several, and what
/// the user has to do where there is none or it failed.
class UnifiedPushSettings extends StatelessWidget {
  const UnifiedPushSettings({super.key, required this.enabled});

  final bool enabled;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<UnifiedPushProvider?>(
      valueListenable: UnifiedPushProvider.running,
      builder: (context, provider, _) => provider == null
          ? const SizedBox.shrink()
          : _ProviderSettings(
              key: ObjectKey(provider),
              provider: provider,
              enabled: enabled,
            ),
    );
  }
}

class _ProviderSettings extends StatefulWidget {
  const _ProviderSettings({
    super.key,
    required this.provider,
    required this.enabled,
  });

  final UnifiedPushProvider provider;
  final bool enabled;

  @override
  State<_ProviderSettings> createState() => _ProviderSettingsState();
}

class _ProviderSettingsState extends State<_ProviderSettings> {
  @override
  void initState() {
    super.initState();
    // A distributor may have been installed or removed since the app started.
    widget.provider.refresh();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return ValueListenableBuilder<UnifiedPushState>(
      valueListenable: widget.provider.state,
      builder: (context, state, _) {
        if (state.phase == UnifiedPushPhase.starting) {
          return const SizedBox.shrink();
        }
        if (state.phase
            case UnifiedPushPhase.noDistributor ||
                UnifiedPushPhase.unavailable) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Note(
                state.phase == UnifiedPushPhase.unavailable
                    ? l10n.settingsUnifiedPushUnavailable
                    : state.ended
                    ? l10n.settingsUnifiedPushEnded
                    : l10n.settingsUnifiedPushNoDistributor,
              ),
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  child: TextButton(
                    onPressed: widget.enabled ? widget.provider.refresh : null,
                    child: Text(l10n.settingsUnifiedPushLookAgain),
                  ),
                ),
              ),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Subheader(l10n.settingsUnifiedPushDistributor),
            RadioGroup<String>(
              groupValue: state.distributor,
              onChanged: (id) {
                if (id != null && id != state.distributor) {
                  widget.provider.choose(id);
                }
              },
              child: Column(
                children: [
                  for (final distributor in state.distributors)
                    RadioListTile<String>(
                      value: distributor.id,
                      enabled: widget.enabled,
                      title: Text(distributor.name),
                    ),
                ],
              ),
            ),
            _Note(_statusOf(l10n, state)),
          ],
        );
      },
    );
  }

  static String _statusOf(AppLocalizations l10n, UnifiedPushState state) {
    final name = _nameOf(state);
    return switch (state.phase) {
      UnifiedPushPhase.registering => l10n.settingsUnifiedPushRegistering(name),
      UnifiedPushPhase.registered => l10n.settingsUnifiedPushRegistered(name),
      UnifiedPushPhase.failed => switch (state.failureReason) {
        'NETWORK' => l10n.settingsUnifiedPushFailedNetwork(name),
        'ACTION_REQUIRED' => l10n.settingsUnifiedPushFailedActionRequired(name),
        UnifiedPushRegistrationFailed.unreachable =>
          l10n.settingsUnifiedPushFailedUnreachable(name),
        UnifiedPushRegistrationFailed.nameTaken =>
          l10n.settingsUnifiedPushFailedNameTaken,
        _ => l10n.settingsUnifiedPushFailed(name),
      },
      UnifiedPushPhase.chooseDistributor when state.ended =>
        l10n.settingsUnifiedPushEnded,
      UnifiedPushPhase.starting ||
      UnifiedPushPhase.unavailable ||
      UnifiedPushPhase.noDistributor ||
      UnifiedPushPhase.chooseDistributor => l10n.settingsUnifiedPushChoose,
    };
  }

  static String _nameOf(UnifiedPushState state) {
    for (final UnifiedPushDistributor distributor in state.distributors) {
      if (distributor.id == state.distributor) {
        return distributor.name;
      }
    }
    return state.distributor ?? '';
  }
}

class _Subheader extends StatelessWidget {
  const _Subheader(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Text(
        text,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}
