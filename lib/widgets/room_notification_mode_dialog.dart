/// The per-room notification mode picker on the room details page.
library;

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/native/hub.dart';

typedef RoomNotificationModeSaver = Future<void> Function(
  String roomId,
  RoomNotificationMode mode,
);

/// Lets the user pick [roomId]'s mode and saves it before closing. A failed
/// save keeps the dialog open on the previous mode with the reason inline, so
/// the selection never shows a mode the server did not accept. [currentMode]
/// is only the starting point: the selection follows changes made elsewhere,
/// e.g. on another device, while the dialog is open.
///
/// Completes with the saved mode, or null when dismissed.
Future<RoomNotificationMode?> showRoomNotificationModeDialog(
  BuildContext context, {
  required String roomId,
  required RoomNotificationMode currentMode,
  RoomNotificationModeSaver save = Hub.setRoomNotificationMode,
}) {
  return showDialog<RoomNotificationMode>(
    context: context,
    builder: (context) => RoomNotificationModeDialog(
      roomId: roomId,
      currentMode: currentMode,
      save: save,
    ),
  );
}

/// [roomId]'s mode each time the hub re-emits the room, which it does after
/// every push rule change, local or remote.
Stream<RoomNotificationMode> roomNotificationModeUpdates(String roomId) {
  final subscriptions = <StreamSubscription<RoomSummary>>[];
  late final StreamController<RoomNotificationMode> controller;
  void forward(RoomSummary room) => controller.add(room.notificationMode);
  controller = StreamController(
    onListen: () => subscriptions
      ..add(
        HubEvents.roomSummary
            .where((room) => room.id == roomId)
            .listen(forward),
      )
      ..add(
        HubEvents.roomList
            .expand((rooms) => rooms.where((room) => room.id == roomId))
            .listen(forward),
      ),
    onCancel: () =>
        Future.wait(subscriptions.map((subscription) => subscription.cancel())),
  );
  return controller.stream;
}

IconData roomNotificationModeIcon(RoomNotificationMode mode) {
  return switch (mode) {
    RoomNotificationMode.allMessages => Icons.notifications_outlined,
    RoomNotificationMode.mentionsOnly => Icons.notifications_paused_outlined,
    RoomNotificationMode.mute => Icons.notifications_off_outlined,
  };
}

String roomNotificationModeLabel(
  AppLocalizations l10n,
  RoomNotificationMode mode,
) {
  return switch (mode) {
    RoomNotificationMode.allMessages => l10n.roomNotificationModeAllMessages,
    RoomNotificationMode.mentionsOnly => l10n.roomNotificationModeMentionsOnly,
    RoomNotificationMode.mute => l10n.roomNotificationModeMute,
  };
}

class RoomNotificationModeDialog extends StatefulWidget {
  final String roomId;
  final RoomNotificationMode currentMode;
  final RoomNotificationModeSaver save;

  const RoomNotificationModeDialog({
    super.key,
    required this.roomId,
    required this.currentMode,
    required this.save,
  });

  @override
  State<RoomNotificationModeDialog> createState() =>
      _RoomNotificationModeDialogState();
}

class _RoomNotificationModeDialogState
    extends State<RoomNotificationModeDialog> {
  late RoomNotificationMode _savedMode = widget.currentMode;
  late final StreamSubscription<RoomNotificationMode> _modeUpdates;
  RoomNotificationMode? _savingMode;
  String? _error;

  @override
  void initState() {
    super.initState();
    _modeUpdates = roomNotificationModeUpdates(widget.roomId).listen((mode) {
      if (mode != _savedMode) setState(() => _savedMode = mode);
    });
  }

  @override
  void dispose() {
    unawaited(_modeUpdates.cancel());
    super.dispose();
  }

  /// Saves even a mode that looks unchanged: the selection may still trail a
  /// change made on another device, and skipping the write would leave the
  /// room on a mode the user just chose against.
  Future<void> _select(RoomNotificationMode mode) async {
    if (_savingMode != null) return;
    setState(() {
      _savingMode = mode;
      _error = null;
    });
    HubException? error;
    try {
      await widget.save(widget.roomId, mode);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop(mode);
      return;
    }
    final l10n = context.l10n;
    setState(() {
      _savingMode = null;
      _error = hubErrorMessage(
        l10n,
        l10n.roomNotificationModeSaveFailed,
        error!,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final settings = AppSettingsScope.maybeOf(context);
    final globalHint = switch (settings) {
      AppSettingsController(notificationsEnabled: false) =>
        l10n.roomNotificationModeGloballyOff,
      AppSettingsController(notifyMentionsOnly: true) =>
        l10n.roomNotificationModeGloballyMentionsOnly,
      _ => null,
    };
    final savingMode = _savingMode;

    return AlertDialog(
      title: Text(l10n.roomNotificationModeTitle),
      contentPadding: const EdgeInsets.symmetric(vertical: 16),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          RadioGroup<RoomNotificationMode>(
            groupValue: _savedMode,
            onChanged: (mode) {
              if (mode != null) _select(mode);
            },
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final mode in RoomNotificationMode.values)
                  RadioListTile<RoomNotificationMode>(
                    value: mode,
                    enabled: savingMode == null,
                    secondary: mode == savingMode
                        ? const SizedBox.square(
                            dimension: 20,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Icon(roomNotificationModeIcon(mode)),
                    title: Text(roomNotificationModeLabel(l10n, mode)),
                  ),
              ],
            ),
          ),
          if (_error case final error?)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Text(
                error,
                style: textTheme.bodyMedium?.copyWith(color: colorScheme.error),
              ),
            ),
          if (globalHint != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 0),
              child: Text(
                globalHint,
                style: textTheme.bodySmall?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      ],
    );
  }
}
