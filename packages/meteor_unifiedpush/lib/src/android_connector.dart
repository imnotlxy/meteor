import 'dart:async';
import 'dart:ui';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'connector.dart';

const _channel = MethodChannel('cc.lxy.meteor/unifiedpush');
const _events = EventChannel('cc.lxy.meteor/unifiedpush/events');
const _background = MethodChannel('cc.lxy.meteor/unifiedpush/background');

/// UnifiedPush on Android, through UnifiedPush's connector library in
/// `MeteorUnifiedPushPlugin`. Pushes never come here: they go to the
/// background handler, in an engine of their own (see
/// [UnifiedPushBackground]).
class AndroidUnifiedPushConnector implements UnifiedPushConnector {
  late final Stream<UnifiedPushEvent> _eventStream = _events
      .receiveBroadcastStream()
      .map(_eventOf)
      .where((event) => event != null)
      .cast<UnifiedPushEvent>();

  /// Makes [handler] what runs for pushes that come while the app is not in
  /// front. It runs in an engine of its own, so it must be a top-level
  /// function marked `@pragma('vm:entry-point')`, and has to call
  /// [UnifiedPushBackground.listen].
  static Future<void> setBackgroundHandler(
    Future<void> Function() handler,
  ) async {
    final handle = PluginUtilities.getCallbackHandle(handler);
    if (handle == null) {
      throw ArgumentError('The handler must be a top-level function');
    }
    await _channel.invokeMethod<void>(
      'setBackgroundHandler',
      handle.toRawHandle(),
    );
  }

  @override
  Future<List<UnifiedPushDistributor>> distributors() async {
    final found = await _channel.invokeListMethod<Map<Object?, Object?>>(
      'distributors',
    );
    return [
      for (final distributor in found ?? const <Map<Object?, Object?>>[])
        if (distributor case {'id': final String id, 'name': final String name})
          UnifiedPushDistributor(id: id, name: name),
    ];
  }

  @override
  Future<String?> distributor() => _channel.invokeMethod<String>('distributor');

  @override
  Future<void> register(String distributor) =>
      _channel.invokeMethod<void>('register', distributor);

  @override
  Future<void> unregister() => _channel.invokeMethod<void>('unregister');

  @override
  Future<String?> endpoint() => _channel.invokeMethod<String>('endpoint');

  @override
  Future<bool> registrationEnded() async =>
      await _channel.invokeMethod<bool>('registrationEnded') ?? false;

  /// Nothing is held: the connector library acts on broadcasts only.
  @override
  Future<void> close() async {}

  @override
  Stream<UnifiedPushEvent> get events => _eventStream;

  static UnifiedPushEvent? _eventOf(Object? event) => switch (event) {
    {'type': 'newEndpoint', 'endpoint': final String endpoint} =>
      UnifiedPushNewEndpoint(endpoint),
    {'type': 'unregistered'} => const UnifiedPushUnregistered(),
    {'type': 'registrationFailed', 'reason': final String? reason} =>
      UnifiedPushRegistrationFailed(reason),
    _ => null,
  };
}

/// The side of the background engine that `MeteorUnifiedPushPlugin` starts
/// for pushes.
abstract final class UnifiedPushBackground {
  /// Takes the pushes of this engine with [handle], one after another; the
  /// plugin keeps the process up until each [handle] has completed.
  static Future<void> listen(
    Future<void> Function(Uint8List content) handle,
  ) async {
    WidgetsFlutterBinding.ensureInitialized();
    _background.setMethodCallHandler((call) async {
      if (call.method == 'message' && call.arguments is Uint8List) {
        try {
          await handle(call.arguments as Uint8List);
        } on Object catch (error, stack) {
          debugPrint('UnifiedPushBackground: $error\n$stack');
        }
      }
    });
    await _background.invokeMethod<void>('ready');
  }
}
