import 'package:flutter/services.dart';

/// The chat's short sounds through the system's sound effects: a `SoundPool`
/// with the notification's audio attributes on Android, system sounds on iOS
/// and macOS. Both keep the system's silent and do not disturb modes and its
/// notification volume, and neither asks for the audio focus nor touches the
/// audio session that calls and voice messages set up. Other platforms have
/// no implementation.
abstract final class SystemChatSounds {
  static const MethodChannel _channel = MethodChannel(
    'cc.lxy.meteor/chat_sounds',
  );

  /// Loads the WAV files of [soundsByName] ahead of playing them.
  static Future<void> prepare(Map<String, Uint8List> soundsByName) =>
      _channel.invokeMethod<void>('prepare', soundsByName);

  /// Plays a sound loaded by [prepare] and returns without waiting for it.
  static Future<void> play(String name) =>
      _channel.invokeMethod<void>('play', name);

  static Future<void> release() => _channel.invokeMethod<void>('release');
}
