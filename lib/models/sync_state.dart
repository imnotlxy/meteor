import 'package:meteor/models/json.dart';
import 'package:meteor/services/native/hub.dart';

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

  /// Why sync fails, for `describeSyncError` to put into words.
  final HubErrorCode? errorCode;

  /// The raw English error chain, only for those who asked for more error
  /// messages.
  final String? errorDetails;
  final DateTime? retryAt;
  final bool persistent;

  const SyncStatus({
    required this.state,
    this.errorCode,
    this.errorDetails,
    this.retryAt,
    this.persistent = false,
  });

  static const initial = SyncStatus(state: SyncState.updating);

  factory SyncStatus.fromJson(JsonMap json) {
    final retryAtMillis = json.integerOrNull('retryAtMillis');
    final errorCode = json.stringOrNull('errorCode');
    return SyncStatus(
      state: SyncState.fromJson(json['state']),
      errorCode: errorCode == null ? null : HubErrorCode.fromWire(errorCode),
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
      other.errorCode == errorCode &&
      other.errorDetails == errorDetails &&
      other.retryAt == retryAt &&
      other.persistent == persistent;

  @override
  int get hashCode =>
      Object.hash(state, errorCode, errorDetails, retryAt, persistent);
}
