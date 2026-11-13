// The short sounds of the chat the user looks at: one when a message they
// sent comes back from the server, one when someone else's arrives. Away from
// the room, or with the app behind others, the notifications speak instead.
// The sounds keep quiet in a muted room, during a call or a recording and
// behind the app lock; the platform outputs keep the system's silent and do
// not disturb modes and never take the audio from other apps.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor_media/meteor_media.dart';

enum ChatSound {
  send('assets/sounds/chat_send.wav'),
  receive('assets/sounds/chat_receive.wav');

  const ChatSound(this.asset);

  final String asset;
}

/// The sound a change of a room's live timeline calls for, and whether a
/// message it brought mentions the user.
typedef ChatSoundCue = ({ChatSound sound, bool isMention});

/// What the live timeline going from [before] to [after] sounds like: the
/// send sound once the server echoes a message this device sent, the
/// receive sound when others' messages join at the bottom. A change brings
/// at most one sound, the user's own message first.
///
/// Messages coming in above the newest one known are history, and a
/// timeline that showed nothing has nothing to tell its news from.
ChatSoundCue? chatSoundCueOf(
  List<ChatMessage> before,
  List<ChatMessage> after,
) {
  final beforeById = {for (final message in before) message.id: message};
  final echoed = after.any(
    (message) =>
        message.isMe &&
        message.transactionId == null &&
        beforeById[message.id]?.transactionId != null,
  );
  if (echoed) return (sound: ChatSound.send, isMention: false);

  // Local echoes stay below what the server sent until it echoes them, so
  // only the server's own events tell where the news starts.
  final newestKnown = after.lastIndexWhere(
    (message) =>
        message.transactionId == null && beforeById.containsKey(message.id),
  );
  if (newestKnown < 0) return null;
  final arrived = after
      .skip(newestKnown + 1)
      .where(
        (message) =>
            !message.isMe && !message.isSystem && message.transactionId == null,
      )
      .toList(growable: false);
  if (arrived.isEmpty) return null;
  return (
    sound: ChatSound.receive,
    isMention: arrived.any((message) => message.isHighlighted),
  );
}

/// Where the sounds are heard. Plays without waiting for the sound to end
/// and swallows what keeps it from playing: nothing depends on a sound.
abstract interface class ChatSoundOutput {
  /// Loads the sounds, so the first one plays without delay.
  void prepare();

  void play(ChatSound sound);

  void dispose();

  /// The system's sound effects on Android, iOS and macOS, which keep its
  /// silent and do not disturb modes and its notification volume; the app's
  /// player elsewhere.
  static ChatSoundOutput forPlatform() {
    if (!kIsWeb && (Platform.isLinux || Platform.isWindows)) {
      return PlayerChatSoundOutput();
    }
    return const SystemChatSoundOutput();
  }
}

/// [SystemChatSounds] of meteor_media, handed the bytes of the assets.
class SystemChatSoundOutput implements ChatSoundOutput {
  const SystemChatSoundOutput();

  @override
  void prepare() => _settle(_prepare());

  static Future<void> _prepare() async {
    final soundsByName = {
      for (final sound in ChatSound.values)
        sound.name: (await rootBundle.load(sound.asset)).buffer.asUint8List(),
    };
    await SystemChatSounds.prepare(soundsByName);
  }

  @override
  void play(ChatSound sound) => _settle(SystemChatSounds.play(sound.name));

  @override
  void dispose() => _settle(SystemChatSounds.release());

  static void _settle(Future<void> call) {
    unawaited(
      call.catchError(
        (Object _) {},
        test: (error) =>
            error is PlatformException || error is MissingPluginException,
      ),
    );
  }
}

/// The app's audio player, GStreamer on Linux, with a player per sound
/// loaded ahead.
class PlayerChatSoundOutput implements ChatSoundOutput {
  final Map<ChatSound, AudioPlayer> _players = {};

  @override
  void prepare() {
    for (final sound in ChatSound.values) {
      if (_players.containsKey(sound)) continue;
      final player = _players[sound] = AudioPlayer(
        handleInterruptions: false,
        handleAudioSessionActivation: false,
      );
      unawaited(
        player
            .setAsset(sound.asset)
            .then<void>((_) {})
            .catchError((Object _) {}, test: _isPlayback),
      );
    }
  }

  @override
  void play(ChatSound sound) {
    final player = _players[sound];
    if (player == null) return;
    unawaited(_restart(player));
  }

  static Future<void> _restart(AudioPlayer player) async {
    try {
      await player.seek(Duration.zero);
      // Completes only once the sound has ended.
      unawaited(player.play().catchError((Object _) {}, test: _isPlayback));
    } on Object catch (error) {
      if (!_isPlayback(error)) rethrow;
    }
  }

  static bool _isPlayback(Object error) =>
      error is PlayerException ||
      error is PlayerInterruptedException ||
      error is PlatformException;

  @override
  void dispose() {
    for (final player in _players.values) {
      unawaited(player.dispose());
    }
    _players.clear();
  }
}

/// Decides whether a cue from an open room is heard, and plays it.
class ChatSounds {
  /// [isOccupied] tells whether something else has the user's ears or wants
  /// the app quiet now: a call, one ringing, the app lock.
  ChatSounds({
    required this._settings,
    required this._output,
    required this._isOccupied,
    @visibleForTesting Duration Function()? elapsed,
  }) : _elapsed = elapsed ?? _sinceStart {
    _output.prepare();
  }

  static Duration _sinceStart() => _clock.elapsed;
  static final _clock = Stopwatch()..start();

  /// Sounds closer than this would run together, as when sync catches up
  /// message after message.
  static const minimumGap = Duration(seconds: 1);

  final AppSettingsController _settings;
  final ChatSoundOutput _output;
  final bool Function() _isOccupied;
  final Duration Function() _elapsed;

  AppLifecycleState _lifecycle = AppLifecycleState.resumed;
  final Set<Object> _recorders = {};
  Duration? _lastPlayed;

  void setLifecycle(AppLifecycleState state) => _lifecycle = state;

  /// Whether [recorder] is recording now.
  void setRecording(Object recorder, {required bool recording}) {
    if (recording) {
      _recorders.add(recorder);
    } else {
      _recorders.remove(recorder);
    }
  }

  /// Plays [cue] of a room shown in front, set to [roomMode], unless
  /// something keeps it quiet. In a room that notifies of mentions only, only
  /// they and the user's own messages sound.
  void cue(ChatSoundCue cue, {required RoomNotificationMode roomMode}) {
    if (!_settings.playChatSounds ||
        _lifecycle != AppLifecycleState.resumed ||
        _recorders.isNotEmpty ||
        _isOccupied()) {
      return;
    }
    final roomAllows = switch (roomMode) {
      RoomNotificationMode.mute => false,
      RoomNotificationMode.mentionsOnly =>
        cue.sound == ChatSound.send || cue.isMention,
      RoomNotificationMode.allMessages => true,
    };
    if (!roomAllows) return;
    final now = _elapsed();
    if (_lastPlayed case final last? when now - last < minimumGap) return;
    _lastPlayed = now;
    _output.play(cue.sound);
  }

  void dispose() => _output.dispose();
}

/// Exposes the app's [ChatSounds] to the chat rooms.
class ChatSoundsScope extends InheritedWidget {
  const ChatSoundsScope({
    required this.sounds,
    required super.child,
    super.key,
  });

  final ChatSounds sounds;

  static ChatSounds? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ChatSoundsScope>()?.sounds;

  @override
  bool updateShouldNotify(ChatSoundsScope oldWidget) =>
      sounds != oldWidget.sounds;
}
