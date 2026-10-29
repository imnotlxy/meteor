import 'package:meteor/models/json.dart';

/// Coarse state of the Rust sliding sync service, mirrored from `SyncState` in
/// `native/hub/src/dto/auth.rs`.
///
/// `updating` means the room list has not caught up since sync (re)started or
/// since the last failure, so it may still be stale.
enum SyncState {
  connecting,
  updating,
  idle;

  static SyncState fromJson(Object? json) => switch (json) {
    'connecting' => SyncState.connecting,
    'idle' => SyncState.idle,
    _ => SyncState.updating,
  };
}

/// [SyncState] plus why the last sync failed, mirrored from `SyncStatusData`.
///
/// The error fields and [retryAt] are only set while [state] is
/// [SyncState.connecting] after a failed attempt. [persistent] errors are not
/// fixed by retrying (e.g. the server lacks sliding sync), unlike the usual
/// timeouts and refused connections.
class SyncStatus {
  final SyncState state;

  /// Short cause, suitable for a single line.
  final String? error;

  /// Full error chain for a details view.
  final String? errorDetails;
  final DateTime? retryAt;
  final bool persistent;

  const SyncStatus({
    required this.state,
    this.error,
    this.errorDetails,
    this.retryAt,
    this.persistent = false,
  });

  static const initial = SyncStatus(state: SyncState.updating);

  factory SyncStatus.fromJson(JsonMap json) {
    final retryAtMillis = json.integerOrNull('retryAtMillis');
    return SyncStatus(
      state: SyncState.fromJson(json['state']),
      error: json.stringOrNull('error'),
      errorDetails: json.stringOrNull('errorDetails'),
      retryAt: retryAtMillis == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(retryAtMillis),
      persistent: json['persistent'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is SyncStatus &&
      other.state == state &&
      other.error == error &&
      other.errorDetails == errorDetails &&
      other.retryAt == retryAt &&
      other.persistent == persistent;

  @override
  int get hashCode =>
      Object.hash(state, error, errorDetails, retryAt, persistent);
}
