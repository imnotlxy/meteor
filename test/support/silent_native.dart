import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/meteor_native.dart';

/// A native layer that never sends an event and fails every command, for
/// widgets that only subscribe to hub events such as sync state.
class SilentNative extends MeteorNative {
  SilentNative() : super.forTesting();

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async => const NativeCommandResult(
    ok: false,
    error: 'not faked',
    json: null,
    bytes: null,
  );
}

/// Installs a [SilentNative] around each test of the enclosing group.
void useSilentNative() {
  setUp(() => MeteorNative.instanceForTesting = SilentNative());
  tearDown(() => MeteorNative.instanceForTesting = null);
}
