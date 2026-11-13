import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/byte_budget_cache.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/sync_recovery.dart';

/// Where an avatar's bytes are kept; [roomId] is null for account avatars.
String avatarCacheKey(String? roomId, String avatarUrl) =>
    'avatar|${roomId ?? 'account'}|$avatarUrl';

/// Downloads one copy of an image; null or empty bytes count as a failure.
/// With [refetch], copies kept on disk are dropped first, because the one
/// cached before did not decode.
typedef MediaByteFetch = Future<Uint8List?> Function({required bool refetch});

/// The one in-memory store of downloaded image bytes (avatars, message
/// images, emoticons and stickers), sharing one byte budget, with request
/// deduplication and per-key change listeners.
///
/// Each key holds one copy, either a thumbnail requested for some long side
/// or the original file; a copy only satisfies requests it can serve without
/// losing detail, so a 32px thumbnail never stands in for a larger request.
///
/// A failed key is not downloaded again until something suggests it may
/// work now. Failures that may pass, such as network errors, are retried
/// when media is reachable again: another download succeeds, or sync
/// recovers (see [start]). Failures that will not, such as a missing file,
/// and copies that did not decode wait for the user to ask again. Evicted
/// copies are cheap to restore since Rust keeps media in its disk cache.
class MediaByteCache {
  static const int maxCachedBytes = 96 * 1024 * 1024;

  /// Failures of keys nobody shows are only remembered so scrolling back to
  /// them does not download them again; beyond this many the oldest go.
  static const int maxUnwatchedFailures = 1024;
  static const int maxConcurrentRetries = 4;
  static final MediaByteCache instance = MediaByteCache._();

  late final KeyedListeners _listeners = KeyedListeners(
    onUnwatched: (_) {
      _cache.trim();
      _trimFailures();
    },
  );
  late final ByteBudgetCache<_CachedCopy> _cache = ByteBudgetCache<_CachedCopy>(
    maxBytes: maxCachedBytes,
    sizeOf: (copy) => copy.bytes.lengthInBytes,
    isRetained: _listeners.isWatched,
  );

  /// A key may have several downloads of different sizes in flight; each is
  /// joinable until it finishes.
  final Map<String, List<_CopyRequest>> _inFlightByKey =
      <String, List<_CopyRequest>>{};

  /// In the order they failed, oldest first.
  final Map<String, _Failure> _failures = <String, _Failure>{};

  /// Watched keys waiting for a retry slot, so recovering from an outage
  /// does not start every broken image's download at once.
  final Set<String> _retryQueue = <String>{};
  int _runningRetries = 0;

  /// Bumped by [clear], so retries started before it no longer count.
  int _generation = 0;

  /// Orders downloads by when they started, to tell which failures happened
  /// before a download that got through.
  int _startedDownloads = 0;

  /// Downloaded bytes the engine could not decode. Kept by identity, so a
  /// fresh download starts out trusted again.
  final Expando<bool> _undecodable = Expando<bool>();
  StreamSubscription<SyncStatus>? _syncRecovery;

  MediaByteCache._();

  /// Retries failed downloads whenever sync recovers.
  void start() {
    _syncRecovery ??= listenForSyncRecovery(retryFailed);
  }

  void stop() {
    unawaited(_syncRecovery?.cancel());
    _syncRecovery = null;
  }

  /// Forgets every downloaded image so another account never sees them.
  void clear() {
    _cache.clear();
    _inFlightByKey.clear();
    _failures.clear();
    _retryQueue.clear();
    _runningRetries = 0;
    _generation++;
  }

  /// Returns the cached copy only if it is good enough for [minLongSide] or,
  /// with [original], is the original file.
  Uint8List? cachedBytesFor(
    String key, {
    int minLongSide = 0,
    bool original = false,
  }) {
    final copy = _cache.get(key);
    if (copy == null) {
      return null;
    }
    return copy.satisfies(longSide: minLongSide, original: original)
        ? copy.bytes
        : null;
  }

  /// Whatever copy is cached, even one too small for the caller, to stand in
  /// until a better one arrives.
  Uint8List? bestAvailableBytesFor(String key) => _cache.get(key)?.bytes;

  /// Whether the last download failed and none is still running, so the
  /// image cannot appear without a retry.
  bool isUnavailable(String key) =>
      _failures.containsKey(key) && !_inFlightByKey.containsKey(key);

  /// What made [key] unavailable, if Rust said; see [isUnavailable].
  HubErrorCode? failureOf(String key) =>
      isUnavailable(key) ? _failures[key]?.code : null;

  KeyedSubscription watch(String key, VoidCallback listener) =>
      _listeners.watch(key, listener);

  /// Records that [bytes] of [key] did not decode, so whatever stands in for
  /// a broken picture can show, and asking again downloads a fresh copy.
  void markUndecodable(String key, Uint8List bytes) {
    if (_undecodable[bytes] ?? false) {
      return;
    }
    _undecodable[bytes] = true;
    _listeners.notify(key);
  }

  bool isUndecodable(Uint8List bytes) => _undecodable[bytes] ?? false;

  /// Retries every failure that may pass by now, e.g. once sync recovers.
  /// Images on screen download again a few at a time, off-screen ones when
  /// next shown.
  void retryFailed() => _retryTransientFailures(startedBefore: null);

  @visibleForTesting
  void seedForTesting(String key, Uint8List bytes) {
    _cache.put(key, _CachedCopy(bytes, longSide: 0, isOriginal: true));
  }

  @visibleForTesting
  int get cachedBytesTotalForTesting => _cache.totalBytes;

  @visibleForTesting
  int get failureCountForTesting => _failures.length;

  /// Completes once the download this call started or joined has finished,
  /// or at once when the cache already serves it or the key failed and
  /// [retryIfFailed] is not set. A download is never abandoned: a slow
  /// result still fills the cache, so later callers wait for it instead of
  /// starting duplicates.
  ///
  /// [retryIfFailed] is for what the user asked for just now, such as
  /// tapping a broken image: it downloads again after any failure, and
  /// replaces a cached copy that did not decode.
  ///
  /// [coversEverySize] marks fetched bytes that scale without loss, such as
  /// SVG, which then satisfy any later request.
  Future<void> request(
    String key, {
    required int longSide,
    bool original = false,
    bool retryIfFailed = false,
    bool Function(Uint8List bytes)? coversEverySize,
    required MediaByteFetch fetch,
  }) {
    final cached = _cache.get(key);
    final replacesUndecodable =
        retryIfFailed && cached != null && isUndecodable(cached.bytes);
    if (replacesUndecodable) {
      _cache.remove(key);
    } else if (cached?.satisfies(longSide: longSide, original: original) ??
        false) {
      return Future<void>.value();
    }

    final joinable = _inFlightByKey[key]?.where(
      (request) => request.satisfies(longSide: longSide, original: original),
    );
    if (joinable != null && joinable.isNotEmpty) {
      return joinable.first.completion;
    }

    if (_failures.containsKey(key) && !retryIfFailed) {
      return Future<void>.value();
    }
    _failures.remove(key);
    return _start(
      key,
      _Download(
        longSide: longSide,
        original: original,
        coversEverySize: coversEverySize,
        fetch: fetch,
      ),
      refetch: replacesUndecodable,
      isRetry: false,
    );
  }

  Future<void> _start(
    String key,
    _Download download, {
    required bool refetch,
    required bool isRetry,
  }) {
    final request = _CopyRequest(
      longSide: download.longSide,
      original: download.original,
    );
    (_inFlightByKey[key] ??= <_CopyRequest>[]).add(request);
    request.completion = _fetch(
      key,
      request,
      download,
      order: _startedDownloads++,
      refetch: refetch,
      isRetry: isRetry,
    );
    return request.completion;
  }

  Future<void> _fetch(
    String key,
    _CopyRequest request,
    _Download download, {
    required int order,
    required bool refetch,
    required bool isRetry,
  }) async {
    final session = AccountSession.current;
    Uint8List? bytes;
    var mayPass = false;
    HubErrorCode? code;
    try {
      bytes = await download.fetch(refetch: refetch);
    } on HubException catch (error) {
      code = error.code;
      mayPass = _mayPassLater(error.code);
    }
    if (!session.isCurrent) {
      return;
    }
    final inFlight = _inFlightByKey[key];
    if (inFlight != null) {
      inFlight.remove(request);
      if (inFlight.isEmpty) {
        _inFlightByKey.remove(key);
      }
    }

    if (bytes != null && bytes.isNotEmpty) {
      final fetched = _CachedCopy(
        bytes,
        longSide: request.longSide,
        isOriginal:
            request.original ||
            (download.coversEverySize?.call(bytes) ?? false),
      );
      // Requests for the same key may finish out of order; a smaller copy
      // arriving late must not replace a better one.
      final cached = _cache.get(key);
      if (cached == null || fetched.isBetterThan(cached)) {
        _cache.put(key, fetched);
      }
      _failures.remove(key);
      _listeners.notify(key);
      // Media got through, so whatever failed before this download started
      // may have failed only because media was unreachable then. Retries
      // getting through say the same of failures they ran alongside, which
      // would keep retrying an image that fails on its own.
      if (!isRetry) {
        _retryTransientFailures(startedBefore: order);
      }
      return;
    }

    // Holds back new downloads even while other sizes are still running;
    // those stay joinable and clear the failure once they succeed.
    _failures.remove(key);
    _failures[key] = _Failure(
      download,
      mayPass: mayPass,
      order: order,
      code: code,
    );
    _trimFailures();
    _listeners.notify(key);
  }

  static bool _mayPassLater(HubErrorCode code) => switch (code) {
    HubErrorCode.network ||
    HubErrorCode.timeout ||
    HubErrorCode.rateLimited ||
    HubErrorCode.server ||
    HubErrorCode.storageFull ||
    HubErrorCode.unknown => true,
    HubErrorCode.forbidden ||
    HubErrorCode.incorrectPassword ||
    HubErrorCode.userDeactivated ||
    HubErrorCode.userLocked ||
    HubErrorCode.loginCancelled ||
    HubErrorCode.cancelled ||
    HubErrorCode.accountExists ||
    HubErrorCode.accountInUse ||
    HubErrorCode.refreshTokensRequired ||
    HubErrorCode.needsSignIn ||
    HubErrorCode.wrongAccount ||
    HubErrorCode.folderExists ||
    HubErrorCode.metadataNotRemovable ||
    HubErrorCode.addressInUse ||
    HubErrorCode.invalidServerAddress ||
    HubErrorCode.serverNotFound ||
    HubErrorCode.notMatrixServer ||
    HubErrorCode.insecureDiscovery ||
    HubErrorCode.syncKeepsFailing ||
    HubErrorCode.sessionEnded ||
    HubErrorCode.notFound ||
    HubErrorCode.tooLarge ||
    HubErrorCode.unsupported ||
    HubErrorCode.invalid => false,
  };

  /// With [startedBefore], only failures of downloads that started before
  /// that one: a failure after it means media was reachable, yet that image
  /// still failed.
  void _retryTransientFailures({required int? startedBefore}) {
    final retried = [
      for (final MapEntry(:key, value: failure) in _failures.entries)
        if (failure.mayPass &&
            !_retryQueue.contains(key) &&
            (startedBefore == null || failure.order < startedBefore))
          key,
    ];
    for (final key in retried) {
      if (_listeners.isWatched(key)) {
        _retryQueue.add(key);
      } else {
        _failures.remove(key);
      }
    }
    _runRetries();
  }

  void _runRetries() {
    while (_runningRetries < maxConcurrentRetries && _retryQueue.isNotEmpty) {
      final key = _retryQueue.first;
      _retryQueue.remove(key);
      final failure = _failures[key];
      if (failure == null || _inFlightByKey.containsKey(key)) {
        continue;
      }
      _failures.remove(key);
      if (!_listeners.isWatched(key)) {
        continue;
      }
      _runningRetries++;
      final generation = _generation;
      final completion = _start(
        key,
        failure.download,
        refetch: false,
        isRetry: true,
      );
      _listeners.notify(key);
      unawaited(
        completion.whenComplete(() {
          if (generation == _generation) {
            _runningRetries--;
            _runRetries();
          }
        }),
      );
    }
  }

  void _trimFailures() {
    var unwatched = _failures.keys
        .where((key) => !_listeners.isWatched(key))
        .length;
    if (unwatched <= maxUnwatchedFailures) {
      return;
    }
    final oldestFirst = List<String>.of(_failures.keys);
    for (final key in oldestFirst) {
      if (unwatched <= maxUnwatchedFailures) {
        break;
      }
      if (!_listeners.isWatched(key)) {
        _failures.remove(key);
        _retryQueue.remove(key);
        unwatched--;
      }
    }
  }
}

class _CachedCopy {
  final Uint8List bytes;

  /// The long side the thumbnail was requested for. Servers may return a
  /// smaller thumbnail, but asking again for the same size would not get a
  /// better one; only the original can.
  final int longSide;
  final bool isOriginal;

  const _CachedCopy(
    this.bytes, {
    required this.longSide,
    required this.isOriginal,
  });

  bool satisfies({required int longSide, required bool original}) {
    return isOriginal || (!original && this.longSide >= longSide);
  }

  bool isBetterThan(_CachedCopy other) {
    if (other.isOriginal) {
      return false;
    }
    return isOriginal || longSide > other.longSide;
  }
}

class _CopyRequest {
  final int longSide;
  final bool original;
  late final Future<void> completion;

  _CopyRequest({required this.longSide, required this.original});

  bool satisfies({required int longSide, required bool original}) {
    return this.original || (!original && this.longSide >= longSide);
  }
}

/// What a failed download asked for, so a retry can ask the same.
class _Download {
  final int longSide;
  final bool original;
  final bool Function(Uint8List bytes)? coversEverySize;
  final MediaByteFetch fetch;

  const _Download({
    required this.longSide,
    required this.original,
    required this.coversEverySize,
    required this.fetch,
  });
}

class _Failure {
  final _Download download;

  /// Whether the error may pass on its own, such as a network error, rather
  /// than say the image will never load, such as a missing file.
  final bool mayPass;

  /// When the failed download started, see [MediaByteCache._startedDownloads].
  final int order;

  final HubErrorCode? code;

  const _Failure(
    this.download, {
    required this.mayPass,
    required this.order,
    required this.code,
  });
}
