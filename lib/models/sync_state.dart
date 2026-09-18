/// Coarse state of the Rust sync loop, mirrored from `SyncState` in
/// `native/hub/src/dto/auth.rs`.
///
/// `updating` means no successful sync has completed since the loop (re)started
/// or since the last failure, so the room list may still be stale.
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
