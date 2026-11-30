import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/native/hub.dart';

/// Decides whether an image or video shows before the user asks for it
/// (MSC4278). Rust works out each room's answer from the account's settings,
/// the room's own override and its join rule, and sends it with the room's
/// row; this keeps the latest of them and the messages the user revealed.
///
/// What is hidden is never fetched: the placeholder stands in for the media
/// until the user taps it.
class MediaPreviewPolicy extends ChangeNotifier {
  MediaPreviewPolicy._();

  @visibleForTesting
  MediaPreviewPolicy.forTesting();

  static final MediaPreviewPolicy instance = MediaPreviewPolicy._();

  /// A reveal holds for the app session; scrolled-away bubbles are rebuilt,
  /// so it cannot live in widget state.
  static const int _maxRevealed = 4096;

  /// The account's settings; null until loaded.
  final config = ValueNotifier<MediaPreviewConfig?>(null);

  final Map<String, bool> _roomShows = {};
  final LinkedHashSet<String> _revealed = LinkedHashSet<String>();
  final List<StreamSubscription<Object?>> _subscriptions = [];

  void start() {
    if (_subscriptions.isNotEmpty) {
      return;
    }
    _subscriptions
      ..add(HubEvents.mediaPreviewConfig.listen(_takeConfig))
      ..add(HubEvents.roomList.listen(takeRooms))
      ..add(HubEvents.roomSummary.listen((room) => takeRooms([room])));
  }

  void stop() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
  }

  /// Loads what sync last stored once a session is running; later changes
  /// arrive as events.
  Future<void> reload() async {
    final session = AccountSession.current;
    try {
      final loaded = await Hub.mediaPreviewConfig();
      if (session.isCurrent) {
        _takeConfig(loaded);
      }
    } on HubException {
      // Rooms the list knows have their answer already; others keep their
      // media hidden until the next change.
    }
  }

  @override
  void dispose() {
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    config.dispose();
    super.dispose();
  }

  void clear() {
    config.value = null;
    _roomShows.clear();
    _revealed.clear();
    notifyListeners();
  }

  void _takeConfig(MediaPreviewConfig loaded) {
    config.value = loaded;
    notifyListeners();
  }

  @visibleForTesting
  void takeRooms(Iterable<RoomSummary> rooms) {
    var changed = false;
    for (final room in rooms) {
      changed |= _roomShows[room.id] != room.showsMediaPreviews;
      _roomShows[room.id] = room.showsMediaPreviews;
    }
    if (changed) {
      notifyListeners();
    }
  }

  /// A room the list does not have, such as one the user left, goes by the
  /// account's setting alone, counted as public.
  bool showsIn(String roomId) =>
      _roomShows[roomId] ?? config.value?.mediaPreviews == MediaPreviewMode.on;

  /// The user's own media always shows, as in Element.
  bool shows({
    required String roomId,
    required String messageId,
    required bool isOwn,
  }) => isOwn || _revealed.contains(messageId) || showsIn(roomId);

  void reveal(String messageId) {
    if (!_revealed.add(messageId)) {
      return;
    }
    while (_revealed.length > _maxRevealed) {
      _revealed.remove(_revealed.first);
    }
    notifyListeners();
  }

  Future<void> setMediaPreviews(MediaPreviewMode value) =>
      Hub.setMediaPreviewConfig(mediaPreviews: value);

  Future<void> setHidesInviteAvatars(bool hides) =>
      Hub.setMediaPreviewConfig(hidesInviteAvatars: hides);
}
