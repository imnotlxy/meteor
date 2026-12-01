import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/sync_state.dart';

/// What the room list header shows for a [SyncStatus].
enum SyncIndicator {
  chats,
  connecting,
  updating,
  notSyncing;

  static SyncIndicator of(SyncStatus status) {
    if (status.persistent) {
      return SyncIndicator.notSyncing;
    }
    return switch (status.state) {
      SyncState.idle => SyncIndicator.chats,
      SyncState.connecting => SyncIndicator.connecting,
      SyncState.updating => SyncIndicator.updating,
    };
  }
}

/// Smooths raw sync statuses into what the header should show.
///
/// Timeouts and reconnects often resolve within a second, so a non-idle status
/// only appears after it has lasted [gracePeriod]. Once a new indicator is
/// shown it stays for at least [minimumDisplay] so it never just blinks.
/// Persistent errors skip the grace period because they will not resolve on
/// their own. Status updates that keep the same indicator (e.g. a newly known
/// error cause) are applied right away.
class SyncIndicatorDebouncer extends ValueNotifier<SyncStatus> {
  SyncIndicatorDebouncer({
    this.gracePeriod = const Duration(milliseconds: 1200),
    this.minimumDisplay = const Duration(seconds: 1),
  }) : super(_idle);

  static const _idle = SyncStatus(state: SyncState.idle);

  final Duration gracePeriod;
  final Duration minimumDisplay;

  SyncStatus _latest = _idle;
  Timer? _graceTimer;
  Timer? _holdTimer;

  SyncIndicator get indicator => SyncIndicator.of(value);

  bool _hasStopped = false;

  /// Leaves what is shown as it is, for good: no timer runs on, and what is
  /// added later changes nothing. For an indicator whose account is no
  /// longer followed while a widget may still show it.
  void stop() {
    _hasStopped = true;
    _graceTimer?.cancel();
    _graceTimer = null;
    _holdTimer?.cancel();
    _holdTimer = null;
  }

  void add(SyncStatus status) {
    if (_hasStopped) {
      return;
    }
    _latest = status;
    final next = SyncIndicator.of(status);
    if (next == indicator) {
      _graceTimer?.cancel();
      _graceTimer = null;
      value = status;
      return;
    }
    if (_holdTimer != null) {
      return;
    }
    if (indicator == SyncIndicator.chats && next != SyncIndicator.notSyncing) {
      _graceTimer ??= Timer(gracePeriod, _showLatest);
      return;
    }
    _graceTimer?.cancel();
    _graceTimer = null;
    _show(status);
  }

  void _showLatest() {
    _graceTimer = null;
    _show(_latest);
  }

  void _show(SyncStatus status) {
    value = status;
    if (indicator != SyncIndicator.chats) {
      _holdTimer = Timer(minimumDisplay, () {
        _holdTimer = null;
        add(_latest);
      });
    }
  }

  @override
  void dispose() {
    _graceTimer?.cancel();
    _holdTimer?.cancel();
    super.dispose();
  }
}
