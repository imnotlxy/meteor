import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/link_preview.dart';
import 'package:meteor/services/native/hub.dart';

/// Asks Rust about a page linked to in a message of a room; see
/// [AccountCommands.linkPreview].
typedef LinkPreviewFetcher = Future<LinkPreviewAnswer> Function(
  String roomId,
  String url, {
  required bool inEncryptedRooms,
});

/// The previews of the web pages messages link to, which the homeserver reads
/// for the account (see `native/meteor-matrix/src/ops/link_previews.rs`).
///
/// The account's store keeps every answer for as long as it holds; this keeps
/// the latest ones in memory for as long too, so that a message scrolled back
/// to shows its card at once, and asks once for a page however many messages
/// show it at the same time.
class LinkPreviews {
  static const int _maxEntries = 256;
  static final LinkPreviews instance = LinkPreviews._();

  /// Asks for a preview; replaceable so widget tests can run without Rust.
  @visibleForTesting
  LinkPreviewFetcher fetcher = Hub.linkPreview;

  /// The time answers are fresh against; replaceable so tests can let them
  /// age.
  @visibleForTesting
  DateTime Function() clock = DateTime.now;

  final LinkedHashMap<String, _Answer> _answers =
      LinkedHashMap<String, _Answer>();
  final Map<String, Future<LinkPreview?>> _asking = {};

  /// Bumped by [clear], so that an answer for the previous account is not
  /// kept for the next one.
  int _generation = 0;

  LinkPreviews._();

  /// Whether the page at [url] was asked about and answered, even if the
  /// answer no longer holds; see [isFresh].
  bool isAnswered(String url) => _answers.containsKey(url);

  /// Whether the answer about the page at [url] still holds, so that it is
  /// not asked about again.
  bool isFresh(String url) =>
      _answers[url]?.freshUntil.isAfter(clock()) ?? false;

  /// The preview of the page at [url] if it is answered; see [isAnswered].
  LinkPreview? answered(String url) {
    final answer = _answers.remove(url);
    if (answer == null) {
      return null;
    }
    _answers[url] = answer;
    return answer.preview;
  }

  /// The preview of the page at [url], linked to in a message of [roomId],
  /// or null when it has none to show. An answer is kept for as long as Rust
  /// says it holds; when the homeserver could not be reached or Rust refused
  /// to ask, nothing is kept, so that the page is asked about again the next
  /// time a message shows it.
  Future<LinkPreview?> request(
    String roomId,
    String url, {
    required bool inEncryptedRooms,
  }) {
    if (isFresh(url)) {
      return SynchronousFuture(answered(url));
    }
    return _asking[url] ??= _ask(roomId, url, inEncryptedRooms);
  }

  Future<LinkPreview?> _ask(
    String roomId,
    String url,
    bool inEncryptedRooms,
  ) async {
    final generation = _generation;
    try {
      final answer = await fetcher(
        roomId,
        url,
        inEncryptedRooms: inEncryptedRooms,
      );
      final freshUntil = answer.freshUntil;
      if (generation == _generation) {
        if (freshUntil == null) {
          _answers.remove(url);
        } else {
          _remember(url, _Answer(answer.preview, freshUntil));
        }
      }
      return answer.preview;
    } on HubException {
      return null;
    } finally {
      if (generation == _generation) {
        _asking.remove(url);
      }
    }
  }

  void _remember(String url, _Answer answer) {
    _answers
      ..remove(url)
      ..[url] = answer;
    while (_answers.length > _maxEntries) {
      _answers.remove(_answers.keys.first);
    }
  }

  /// Forgets the previews of the account signed out of or switched away
  /// from, which say what its rooms linked to.
  void clear() {
    _generation++;
    _answers.clear();
    _asking.clear();
  }
}

class _Answer {
  final LinkPreview? preview;
  final DateTime freshUntil;

  const _Answer(this.preview, this.freshUntil);
}
