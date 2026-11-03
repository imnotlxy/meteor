import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/meteor_native.dart';

import 'fake_native.dart';

/// A native layer that sends no event unless a test emits one and fails
/// every command, for widgets that only subscribe to hub events such as
/// sync state.
class SilentNative extends FakeNative {
  SilentNative() : super(failUnanswered: true);
}

/// A [SilentNative] that delivers the sync states a test emits.
class SyncEventsNative extends SilentNative {
  void emitSyncState(String state) => emit('sync_state', {'state': state});
}

/// Installs a [SilentNative] around each test of the enclosing group.
void useSilentNative() {
  setUp(() => MeteorNative.instanceForTesting = SilentNative());
  tearDown(() => MeteorNative.instanceForTesting = null);
}
