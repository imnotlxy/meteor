import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';

/// Room list header title that doubles as a sync indicator, Telegram-style:
/// shows "Chats" when the sync loop is idle, otherwise a small spinner with
/// "Connecting…" or "Updating…".
class SyncStatusTitle extends StatefulWidget {
  const SyncStatusTitle({this.style, super.key});

  final TextStyle? style;

  @override
  State<SyncStatusTitle> createState() => _SyncStatusTitleState();
}

class _SyncStatusTitleState extends State<SyncStatusTitle> {
  late final StreamSubscription<SyncState> _subscription;
  SyncState _state = SyncState.updating;

  @override
  void initState() {
    super.initState();
    _subscription = HubEvents.syncState.listen(_setState);
    unawaited(_loadInitialState());
  }

  Future<void> _loadInitialState() async {
    try {
      _setState(await Hub.syncState());
    } on HubException {
      // The pushed `sync_state` stream will catch up.
    }
  }

  void _setState(SyncState state) {
    if (!mounted || _state == state) {
      return;
    }
    setState(() {
      _state = state;
    });
  }

  @override
  void dispose() {
    _subscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = widget.style ?? Theme.of(context).appBarTheme.titleTextStyle;
    final label = switch (_state) {
      SyncState.idle => 'Chats',
      SyncState.connecting => 'Connecting…',
      SyncState.updating => 'Updating…',
    };

    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 200),
      child: Row(
        key: ValueKey(_state),
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_state != SyncState.idle) ...[
            SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(width: 12),
          ],
          Text(label, style: style),
        ],
      ),
    );
  }
}
