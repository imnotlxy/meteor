/// What Meteor's own plugins share.
library;

import 'package:flutter/services.dart';

/// A platform call that failed for a reason the plugin tells apart in
/// [error], from the error code the platform side answered with.
class PlatformCallException<E extends Enum> implements Exception {
  final E error;

  /// The platform's own explanation, worded for developers unless a plugin
  /// says otherwise.
  final String? message;

  const PlatformCallException(this.error, [this.message]);

  @override
  String toString() => 'PlatformCallException<$E>(${error.name}, $message)';
}

/// Awaits [call], turning a [PlatformException] it throws into a
/// [PlatformCallException] with the reason [errorOf] reads from its code.
Future<T> withPlatformErrors<T, E extends Enum>(
  Future<T> Function() call,
  E Function(String code) errorOf,
) async {
  try {
    return await call();
  } on PlatformException catch (error) {
    throw PlatformCallException<E>(errorOf(error.code), error.message);
  }
}
