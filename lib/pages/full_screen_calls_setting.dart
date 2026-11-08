import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor_telecom/meteor_telecom.dart';

/// Whether Android lets the app cover the screen for a call, and where the
/// user changes that.
abstract interface class FullScreenCallAccess {
  Future<bool> allowed();

  Future<void> openSettings();
}

class TelecomFullScreenCallAccess implements FullScreenCallAccess {
  const TelecomFullScreenCallAccess();

  @override
  Future<bool> allowed() => MeteorTelecom.instance.canUseFullScreenIntent();

  @override
  Future<void> openSettings() =>
      MeteorTelecom.instance.openFullScreenIntentSettings();
}

/// Leads to the system setting for full screen calls, only while Android
/// does not let Meteor use them; it asks again whenever the user comes back
/// to the app, such as from that setting.
class FullScreenCallsSetting extends StatefulWidget {
  const FullScreenCallsSetting({
    super.key,
    this.access = const TelecomFullScreenCallAccess(),
  });

  final FullScreenCallAccess access;

  @override
  State<FullScreenCallsSetting> createState() => _FullScreenCallsSettingState();
}

class _FullScreenCallsSettingState extends State<FullScreenCallsSetting> {
  late final AppLifecycleListener _lifecycle;
  bool _allowed = true;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _check);
    _check();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    final allowed = await widget.access.allowed();
    if (mounted && allowed != _allowed) setState(() => _allowed = allowed);
  }

  @override
  Widget build(BuildContext context) {
    if (_allowed) return const SizedBox.shrink();
    final l10n = context.l10n;
    return SettingsGroup(
      children: [
        ListTile(
          leading: const Icon(Icons.fullscreen),
          title: Text(l10n.settingsFullScreenCalls),
          subtitle: Text(l10n.settingsFullScreenCallsDescription),
          trailing: const Icon(Icons.open_in_new),
          onTap: () => unawaited(widget.access.openSettings()),
        ),
      ],
    );
  }
}
