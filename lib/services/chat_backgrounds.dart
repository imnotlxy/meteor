import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/services/atomic_file.dart';
import 'package:meteor/services/native/hub.dart';

/// An image that cannot serve as a chat background.
class UnreadableChatBackgroundImage implements Exception {
  const UnreadableChatBackgroundImage();
}

/// An account's chat backgrounds: one for the account and one for
/// each room that overrides it.
///
/// They stay on this device, in the account's `chat_backgrounds/` directory:
/// `settings.json` says what shows where, and the chosen images sit next to
/// it. Rust creates the directory while the account runs and removes it with
/// the account, which can happen without notice, so nothing here creates it:
/// a write that comes too late fails instead of bringing it back.
class ChatBackgroundStore extends ChangeNotifier {
  ChatBackgroundStore(this._hub);

  final AccountCommands _hub;
  bool _hasEnded = false;

  static const _settingsFileName = 'settings.json';
  static const _accountKey = 'account';
  static const _roomsKey = 'rooms';

  /// Enough pixels to reach the image data, and few enough for any image.
  static const _validationWidth = 64;

  static final _random = Random.secure();

  String? _directory;
  ChatBackground _accountBackground = const PlainChatBackground();
  Map<String, ChatBackground> _roomBackgrounds = const {};

  /// The write under way in each directory, of whichever session of its
  /// account made it: the next session reads the directory only after it.
  /// Gone once written, rather than a completed future: a future keeps the
  /// zone it was made in, and awaiting it schedules there.
  static final Map<String, Future<void>> _lastWrites = {};

  /// Runs ahead of each write, to hold it back in tests.
  @visibleForTesting
  Future<void> Function()? beforeWrite;

  /// Whether the account's backgrounds are loaded. Until then they cannot be
  /// changed, as the load would replace the change.
  bool get isReady => _directory != null;

  ChatBackground get accountBackground => _accountBackground;

  /// What [roomId] sets for itself, `null` when it follows the account.
  ChatBackground? roomOverride(String roomId) => _roomBackgrounds[roomId];

  ChatBackground backgroundOf(String roomId) =>
      _roomBackgrounds[roomId] ?? _accountBackground;

  /// Where [background] is stored, `null` while no account is loaded.
  String? imagePath(ImageChatBackground background) {
    final directory = _directory;
    return directory == null
        ? null
        : '$directory${Platform.pathSeparator}${background.file}';
  }

  /// Loads the backgrounds of the account once its session runs.
  void start() => unawaited(reload());

  @visibleForTesting
  Future<void> reload({
    @visibleForTesting Future<String> Function()? directory,
  }) async {
    final String resolved;
    try {
      resolved = await (directory ?? _hub.chatBackgroundDir)();
    } on HubException catch (error) {
      debugPrint('ChatBackgroundStore: no directory: $error');
      return;
    }
    // Switching away and back can overtake the last write of this account.
    await _lastWrites[resolved];
    final settings = await _read(resolved);
    // Loaded for a session that ended meanwhile, it would let the pages
    // still on screen write to the account again.
    if (_hasEnded || _directory == resolved) {
      return;
    }
    _directory = resolved;
    _accountBackground =
        ChatBackground.fromJson(settings[_accountKey]) ??
        const PlainChatBackground();
    _roomBackgrounds = _roomBackgroundsFrom(settings[_roomsKey]);
    notifyListeners();
  }

  /// Forgets the account, whose session ended; its files stay for its next
  /// start. Nothing is written from here on.
  void end() {
    _hasEnded = true;
    _directory = null;
    _accountBackground = const PlainChatBackground();
    _roomBackgrounds = const {};
    notifyListeners();
  }

  Future<void> setAccountBackground(ChatBackground background) async {
    if (!isReady) {
      return;
    }
    final replaced = _accountBackground;
    _accountBackground = background;
    await _saved(replaced: replaced);
  }

  Future<void> setRoomBackground(String roomId, ChatBackground background) =>
      _replaceRoomBackground(roomId, background);

  /// Makes [roomId] follow the account again.
  Future<void> clearRoomBackground(String roomId) =>
      _replaceRoomBackground(roomId, null);

  Future<void> _replaceRoomBackground(
    String roomId,
    ChatBackground? background,
  ) async {
    if (!isReady) {
      return;
    }
    final replaced = _roomBackgrounds[roomId];
    _roomBackgrounds = {
      for (final entry in _roomBackgrounds.entries)
        if (entry.key != roomId) entry.key: entry.value,
      roomId: ?background,
    };
    await _saved(replaced: replaced);
  }

  /// Shows the image of [roomId], or without one of the account, under a
  /// scrim of [opacity] in [brightness], until [saveImageScrim] keeps it.
  /// Called for every step of a slider, which is too often for the disk.
  void previewImageScrim(
    double opacity, {
    required Brightness brightness,
    String? roomId,
  }) {
    final current = roomId == null
        ? _accountBackground
        : _roomBackgrounds[roomId];
    if (current is! ImageChatBackground) {
      return;
    }
    final adjusted = current.withScrim(opacity, brightness);
    if (roomId == null) {
      _accountBackground = adjusted;
    } else {
      _roomBackgrounds = {..._roomBackgrounds, roomId: adjusted};
    }
    notifyListeners();
  }

  Future<void> saveImageScrim() async {
    if (isReady) {
      await _saved(replaced: null);
    }
  }

  /// Copies [image] into the account, so the background outlives the
  /// original, and shows it in [roomId], or without one in the whole account.
  ///
  /// Nothing happens once the account's session has ended or [isWanted]
  /// says the choice no longer stands.
  /// Throws [UnreadableChatBackgroundImage] for an image that cannot be shown.
  Future<void> adoptImage(
    XFile image, {
    required bool Function() isWanted,
    String? roomId,
  }) async {
    bool stillWanted() => !_hasEnded && isWanted();

    final directory = _directory;
    if (directory == null || !stillWanted()) {
      return;
    }
    final background = ImageChatBackground(_newFileName());
    final copy = File('$directory${Platform.pathSeparator}${background.file}');
    try {
      await image.saveTo(copy.path);
      final isShowable = await _decodesFirstFrame(copy);
      if (!stillWanted()) {
        await _deleteQuietly(copy);
        return;
      }
      if (!isShowable) {
        throw const UnreadableChatBackgroundImage();
      }
    } on Object {
      await _deleteQuietly(copy);
      rethrow;
    }
    await (roomId == null
        ? setAccountBackground(background)
        : setRoomBackground(roomId, background));
  }

  Future<void> _saved({required ChatBackground? replaced}) async {
    notifyListeners();
    final directory = _directory;
    if (directory == null) {
      return;
    }
    final contents = jsonEncode({
      _accountKey: _accountBackground.toJson(),
      _roomsKey: {
        for (final entry in _roomBackgrounds.entries)
          entry.key: entry.value.toJson(),
      },
    });
    // In order, as the last of several quick changes has to end up on disk.
    final previous = _lastWrites[directory];
    final write = () async {
      await previous;
      await beforeWrite?.call();
      await writeFileAtomically(
        _settingsFile(directory),
        contents,
        createDirectory: false,
      );
    }();
    final last = _lastWrites[directory] = write.catchError((Object _) {});
    unawaited(
      last.whenComplete(() {
        if (identical(_lastWrites[directory], last)) {
          _lastWrites.remove(directory);
        }
      }),
    );
    try {
      await write;
    } on FileSystemException catch (error) {
      debugPrint('ChatBackgroundStore: not saved: $error');
      return;
    }
    if (replaced is ImageChatBackground && !_isInUse(replaced)) {
      await _deleteQuietly(
        File('$directory${Platform.pathSeparator}${replaced.file}'),
      );
    }
  }

  bool _isInUse(ImageChatBackground image) => [
    _accountBackground,
    ..._roomBackgrounds.values,
  ].any((shown) => shown is ImageChatBackground && shown.file == image.file);

  static File _settingsFile(String directory) =>
      File('$directory${Platform.pathSeparator}$_settingsFileName');

  static Future<Map<String, Object?>> _read(String directory) async {
    try {
      final contents = await _settingsFile(directory).readAsString();
      return switch (jsonDecode(contents)) {
        final Map<String, Object?> settings => settings,
        _ => const {},
      };
    } on FileSystemException {
      return const {};
    } on FormatException {
      return const {};
    }
  }

  static Map<String, ChatBackground> _roomBackgroundsFrom(Object? json) {
    if (json is! Map<String, Object?>) {
      return const {};
    }
    return {
      for (final entry in json.entries)
        entry.key: ?ChatBackground.fromJson(entry.value),
    };
  }

  static String _newFileName() {
    final suffix = List.generate(
      16,
      (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return 'image-$suffix';
  }

  /// An intact header says little: broken image data only shows in decoding.
  static Future<bool> _decodesFirstFrame(File file) async {
    ui.Codec? codec;
    try {
      final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
      codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (width, _) =>
            ui.TargetImageSize(width: min(width, _validationWidth)),
      );
      final frame = await codec.getNextFrame();
      frame.image.dispose();
      return true;
    } on Exception {
      return false;
    } finally {
      codec?.dispose();
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      await file.delete();
    } on FileSystemException {
      return;
    }
  }
}
