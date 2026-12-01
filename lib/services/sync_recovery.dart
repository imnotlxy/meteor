import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';

/// Calls [onRecovered] whenever sync reaches idle after any other state, the
/// moment work that failed while offline most likely succeeds again. The
/// sync is that of the account of [events], or without them of whichever
/// account is in front.
StreamSubscription<SyncStatus> listenForSyncRecovery(
  VoidCallback onRecovered, {
  AccountEventStreams? events,
}) {
  SyncState? lastState;
  return (events ?? HubEvents).syncState.listen((status) {
    final recovered =
        status.state == SyncState.idle && lastState != SyncState.idle;
    lastState = status.state;
    if (recovered) {
      onRecovered();
    }
  });
}
