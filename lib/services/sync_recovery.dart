import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';

/// Calls [onRecovered] whenever sync reaches idle after any other state, the
/// moment work that failed while offline most likely succeeds again.
StreamSubscription<SyncStatus> listenForSyncRecovery(VoidCallback onRecovered) {
  SyncState? lastState;
  return HubEvents.syncState.listen((status) {
    final recovered =
        status.state == SyncState.idle && lastState != SyncState.idle;
    lastState = status.state;
    if (recovered) {
      onRecovered();
    }
  });
}
