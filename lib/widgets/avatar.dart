import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:meteor/services/account_session.dart';
import 'package:meteor/services/byte_budget_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/user_presence.dart';

/// Displays a Matrix room or user avatar with a themed initial fallback.
///
/// When a Matrix room avatar URL is provided, the widget asks Rust to fetch a
/// cached thumbnail through the Matrix SDK so authenticated media works without
/// exposing access tokens to Flutter image providers. With [presenceUserId]
/// it overlays that user's presence dot and follows its changes.
class Avatar extends StatefulWidget {
  final String name;
  final String? avatarUrl;
  final String? roomId;
  final String? presenceUserId;
  final double radius;

  /// Spaces are drawn as rounded squares so they stand apart from rooms, as in
  /// Element.
  final bool isSpace;

  const Avatar({
    super.key,
    required this.name,
    this.avatarUrl,
    this.roomId,
    this.presenceUserId,
    this.radius = 24,
    this.isSpace = false,
  });

  @override
  State<Avatar> createState() => _AvatarState();

  /// Forgets every downloaded avatar so another account never sees them.
  static void clearCache() => _AvatarState._avatarRepository.clear();

  /// Replaces the avatar download so widget tests can run without Rust.
  @visibleForTesting
  static set fetcherForTesting(AvatarFetcher fetcher) =>
      _AvatarState._avatarRepository.fetcher = fetcher;
}

class _AvatarState extends State<Avatar> {
  static const Duration _deferredAvatarRetryDelay = Duration(milliseconds: 250);
  static final _AvatarRepository _avatarRepository = _AvatarRepository();

  Timer? _deferredAvatarRetryTimer;
  _AvatarKeySubscription? _avatarKeySubscription;
  _AvatarImageData? _avatarImage;
  String? _activeAvatarKey;
  int? _imageCacheSize;
  String _fallbackInitial = '?';

  @override
  void initState() {
    super.initState();
    _fallbackInitial = _initialForName(widget.name);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAvatarRequest(scheduleBuild: false);
  }

  @override
  void didUpdateWidget(covariant Avatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.name != widget.name) {
      _fallbackInitial = _initialForName(widget.name);
    }
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.avatarUrl != widget.avatarUrl ||
        oldWidget.radius != widget.radius) {
      _deferredAvatarRetryTimer?.cancel();
      _syncAvatarRequest(scheduleBuild: false);
    }
  }

  @override
  void dispose() {
    _deferredAvatarRetryTimer?.cancel();
    _avatarKeySubscription?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final avatarCircle = _AvatarCircle(
      name: widget.name,
      fallbackInitial: _fallbackInitial,
      radius: widget.radius,
      image: _avatarImage,
      isSpace: widget.isSpace,
    );

    final presenceUserId = widget.presenceUserId;
    if (presenceUserId == null) {
      return avatarCircle;
    }

    return UserPresenceBuilder(
      userId: presenceUserId,
      builder: (context, presence) {
        if (!PresenceDot.isShownFor(presence.state)) {
          return avatarCircle;
        }
        return Stack(
          clipBehavior: Clip.none,
          children: [
            avatarCircle,
            PositionedDirectional(
              end: 0,
              bottom: 0,
              child: PresenceDot(
                state: presence.state,
                size: widget.radius / 2,
                borderColor: Theme.of(context).colorScheme.surface,
              ),
            ),
          ],
        );
      },
    );
  }

  void _syncAvatarRequest({required bool scheduleBuild}) {
    final avatarUrl = widget.avatarUrl;
    final roomId = widget.roomId;
    if (avatarUrl == null || avatarUrl.isEmpty) {
      _watchAvatarKey(null);
      _updateAvatarImage(null, scheduleBuild: scheduleBuild);
      return;
    }

    final avatarKey = _avatarRepository.buildKey(roomId, avatarUrl);
    _watchAvatarKey(avatarKey);
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final imageCacheSize = (widget.radius * 2 * devicePixelRatio).ceil();
    _imageCacheSize = imageCacheSize;
    final cachedImage = _avatarRepository.cachedImageFor(
      avatarKey,
      imageCacheSize,
    );
    _updateAvatarImage(cachedImage, scheduleBuild: scheduleBuild);
    if (!_avatarRepository.needsLargerCopy(avatarKey, imageCacheSize) ||
        _avatarRepository.isUnavailable(avatarKey)) {
      return;
    }

    if (Scrollable.recommendDeferredLoadingForContext(context)) {
      _scheduleDeferredAvatarRetry();
      return;
    }

    _avatarRepository.request(
      roomId: roomId,
      avatarUrl: avatarUrl,
      width: imageCacheSize,
      height: imageCacheSize,
    );
  }

  void _scheduleDeferredAvatarRetry() {
    if (_deferredAvatarRetryTimer?.isActive ?? false) {
      return;
    }

    _deferredAvatarRetryTimer = Timer(_deferredAvatarRetryDelay, () {
      if (mounted) {
        _syncAvatarRequest(scheduleBuild: true);
      }
    });
  }

  void _watchAvatarKey(String? avatarKey) {
    if (_activeAvatarKey == avatarKey) {
      return;
    }

    _avatarKeySubscription?.cancel();
    _avatarKeySubscription = null;
    _activeAvatarKey = avatarKey;
    if (avatarKey == null) {
      return;
    }

    _avatarKeySubscription = _avatarRepository.watch(avatarKey, () {
      _handleAvatarChanged(avatarKey);
    });
  }

  void _handleAvatarChanged(String avatarKey) {
    if (!mounted || _activeAvatarKey != avatarKey) {
      return;
    }

    final imageCacheSize = _imageCacheSize;
    final image = imageCacheSize == null
        ? null
        : _avatarRepository.cachedImageFor(avatarKey, imageCacheSize);
    _updateAvatarImage(image, scheduleBuild: true);
  }

  void _updateAvatarImage(
    _AvatarImageData? image, {
    required bool scheduleBuild,
  }) {
    if (_avatarImage == image) {
      return;
    }
    if (!scheduleBuild || !mounted) {
      _avatarImage = image;
      return;
    }

    setState(() {
      _avatarImage = image;
    });
  }

  String _initialForName(String name) {
    return name.isNotEmpty ? name.characters.first.toUpperCase() : '?';
  }
}

typedef _AvatarChangeListener = void Function();

/// Downloads an avatar thumbnail; `roomId` is null for account avatars.
typedef AvatarFetcher = Future<Uint8List?> Function({
  required String? roomId,
  required String avatarUrl,
  required int width,
  required int height,
});

class _AvatarImageData {
  final Uint8List bytes;
  final bool looksLikeSvg;
  final ImageProvider? imageProvider;

  const _AvatarImageData({
    required this.bytes,
    required this.looksLikeSvg,
    required this.imageProvider,
  });
}

/// Downloaded avatars keyed by room (or account) and URL. Each key keeps the
/// largest copy fetched so far and is fetched again when shown bigger, e.g. a
/// list avatar later opened in a profile page.
class _AvatarRepository {
  static const int _maxCachedBytes = 16 * 1024 * 1024;

  late final ByteBudgetCache<_AvatarEntry> _cache =
      ByteBudgetCache<_AvatarEntry>(
        maxBytes: _maxCachedBytes,
        sizeOf: (entry) => entry.bytes.lengthInBytes,
        isRetained: _listeners.containsKey,
      );
  AvatarFetcher fetcher = _fetchFromHub;
  final Map<String, int> _pendingSizeByKey = <String, int>{};
  final Set<String> _unavailableKeys = <String>{};
  final Map<String, Set<_AvatarChangeListener>> _listeners =
      <String, Set<_AvatarChangeListener>>{};

  static Future<Uint8List?> _fetchFromHub({
    required String? roomId,
    required String avatarUrl,
    required int width,
    required int height,
  }) => roomId == null
      ? Hub.accountAvatar(avatarUrl: avatarUrl, width: width, height: height)
      : Hub.roomAvatar(
          roomId: roomId,
          avatarUrl: avatarUrl,
          width: width,
          height: height,
        );

  void clear() {
    _cache.clear();
    _pendingSizeByKey.clear();
    _unavailableKeys.clear();
  }

  String buildKey(String? roomId, String avatarUrl) {
    return '${roomId ?? 'account'}|$avatarUrl';
  }

  _AvatarImageData? cachedImageFor(String avatarKey, int imageCacheSize) {
    return _cache.get(avatarKey)?.imageDataFor(imageCacheSize);
  }

  /// Whether the cached copy, if any, is too small for [size] pixels.
  bool needsLargerCopy(String avatarKey, int size) {
    final entry = _cache.get(avatarKey);
    return entry == null || !entry.covers(size);
  }

  bool isUnavailable(String avatarKey) {
    return _unavailableKeys.contains(avatarKey);
  }

  _AvatarKeySubscription watch(
    String avatarKey,
    _AvatarChangeListener listener,
  ) {
    (_listeners[avatarKey] ??= <_AvatarChangeListener>{}).add(listener);
    return _AvatarKeySubscription(() {
      final listeners = _listeners[avatarKey];
      if (listeners == null) {
        return;
      }
      listeners.remove(listener);
      if (listeners.isEmpty) {
        _listeners.remove(avatarKey);
        _cache.trim();
      }
    });
  }

  Future<void> request({
    required String? roomId,
    required String avatarUrl,
    required int width,
    required int height,
  }) async {
    final avatarKey = buildKey(roomId, avatarUrl);
    final size = width > height ? width : height;
    final pendingSize = _pendingSizeByKey[avatarKey];
    if (!needsLargerCopy(avatarKey, size) ||
        (pendingSize != null && pendingSize >= size) ||
        _unavailableKeys.contains(avatarKey)) {
      return;
    }

    _pendingSizeByKey[avatarKey] = size;
    final session = AccountSession.current;
    Uint8List? bytes;
    var success = true;
    try {
      bytes = await fetcher(
        roomId: roomId,
        avatarUrl: avatarUrl,
        width: width,
        height: height,
      );
    } on HubException {
      // Transient failure: leave the key retryable instead of marking it
      // unavailable.
      success = false;
    }
    if (!session.isCurrent) {
      return;
    }
    if (_pendingSizeByKey[avatarKey] == size) {
      _pendingSizeByKey.remove(avatarKey);
    }

    final cached = _cache.get(avatarKey);
    if (success && bytes != null && bytes.isNotEmpty) {
      if (cached == null || cached.size < size) {
        _cache.put(avatarKey, _AvatarEntry(bytes, size: size));
      }
    } else if (success && cached == null) {
      _unavailableKeys.add(avatarKey);
    }

    _notify(avatarKey);
  }

  void _notify(String avatarKey) {
    final listeners = _listeners[avatarKey];
    if (listeners == null || listeners.isEmpty) {
      return;
    }

    for (final listener in List<_AvatarChangeListener>.of(listeners)) {
      listener();
    }
  }
}

class _AvatarEntry {
  final Uint8List bytes;

  /// The pixel size the copy was requested for.
  final int size;
  late final bool looksLikeSvg = _looksLikeSvg(bytes);
  final Map<int, _AvatarImageData> _imageDataBySize = <int, _AvatarImageData>{};

  _AvatarEntry(this.bytes, {required this.size});

  bool covers(int size) => looksLikeSvg || this.size >= size;

  _AvatarImageData imageDataFor(int imageCacheSize) {
    return _imageDataBySize[imageCacheSize] ??= _AvatarImageData(
      bytes: bytes,
      looksLikeSvg: looksLikeSvg,
      imageProvider: looksLikeSvg
          ? null
          : ResizeImage(
              MemoryImage(bytes),
              width: imageCacheSize,
              height: imageCacheSize,
            ),
    );
  }

  static bool _looksLikeSvg(Uint8List bytes) {
    final sampleLength = bytes.length < 512 ? bytes.length : 512;
    final sample = String.fromCharCodes(
      bytes,
      0,
      sampleLength,
    ).trimLeft().replaceFirst('\uFEFF', '').toLowerCase();
    return sample.startsWith('<svg') ||
        sample.startsWith('<?xml') && sample.contains('<svg');
  }
}

class _AvatarKeySubscription {
  VoidCallback? _cancel;

  _AvatarKeySubscription(this._cancel);

  void cancel() {
    final cancel = _cancel;
    if (cancel == null) {
      return;
    }
    _cancel = null;
    cancel();
  }
}

class _AvatarCircle extends StatelessWidget {
  final String name;
  final String fallbackInitial;
  final double radius;
  final _AvatarImageData? image;
  final bool isSpace;

  const _AvatarCircle({
    required this.name,
    required this.fallbackInitial,
    required this.radius,
    required this.image,
    required this.isSpace,
  });

  @override
  Widget build(BuildContext context) {
    final image = this.image;
    if (image == null) {
      return _buildFallback();
    }

    if (image.looksLikeSvg) {
      return _clip(
        SvgPicture.memory(
          image.bytes,
          width: radius * 2,
          height: radius * 2,
          fit: BoxFit.cover,
          placeholderBuilder: (context) => _buildFallback(),
          errorBuilder: (context, error, stackTrace) => _buildFallback(),
        ),
      );
    }

    final imageProvider = image.imageProvider;
    if (imageProvider == null) {
      return _buildFallback();
    }

    return _clip(
      Image(
        image: imageProvider,
        width: radius * 2,
        height: radius * 2,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (context, error, stackTrace) => _buildFallback(),
      ),
    );
  }

  Widget _clip(Widget child) {
    if (!isSpace) {
      return ClipOval(child: child);
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(_spaceCornerRadius(radius)),
      child: child,
    );
  }

  Widget _buildFallback() {
    return _AvatarFallback(
      name: name,
      initial: fallbackInitial,
      radius: radius,
      isSpace: isSpace,
    );
  }
}

/// Neutral stand-in while the real name and avatar are still unknown, so no
/// initial derived from placeholder text such as "Loading…" is shown.
class AvatarPlaceholder extends StatelessWidget {
  final double radius;
  final bool isSpace;

  const AvatarPlaceholder({super.key, this.radius = 24, this.isSpace = false});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox.square(
      dimension: radius * 2,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          shape: isSpace ? BoxShape.rectangle : BoxShape.circle,
          borderRadius: isSpace
              ? BorderRadius.circular(_spaceCornerRadius(radius))
              : null,
        ),
        child: Icon(
          isSpace ? Icons.workspaces_outlined : Icons.person_rounded,
          size: radius * (isSpace ? 0.9 : 1.2),
          color: colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// Initial on a tonal container picked from the name, so neighbouring rooms
/// and senders without an avatar are easier to tell apart.
class _AvatarFallback extends StatelessWidget {
  final String name;
  final String initial;
  final double radius;
  final bool isSpace;

  const _AvatarFallback({
    required this.name,
    required this.initial,
    required this.radius,
    required this.isSpace,
  });

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final tones = [
      (colorScheme.primaryContainer, colorScheme.onPrimaryContainer),
      (colorScheme.secondaryContainer, colorScheme.onSecondaryContainer),
      (colorScheme.tertiaryContainer, colorScheme.onTertiaryContainer),
    ];
    final nameHash = name.codeUnits.fold(0, (hash, unit) => hash * 31 + unit);
    final (background, foreground) = tones[nameHash.abs() % tones.length];

    return SizedBox.square(
      dimension: radius * 2,
      child: DecoratedBox(
        decoration: isSpace
            ? BoxDecoration(
                color: background,
                borderRadius: BorderRadius.circular(_spaceCornerRadius(radius)),
              )
            : BoxDecoration(color: background, shape: BoxShape.circle),
        child: Center(
          child: Text(
            initial,
            style: TextStyle(
              fontSize: radius * 5 / 6,
              fontWeight: FontWeight.w600,
              color: foreground,
            ),
          ),
        ),
      ),
    );
  }
}

double _spaceCornerRadius(double radius) => radius / 2;

/// An image picked but not uploaded yet, shaped like the [Avatar] it will
/// become.
class PickedAvatarImage extends StatelessWidget {
  final Uint8List bytes;
  final double radius;
  final bool isSpace;

  const PickedAvatarImage({
    super.key,
    required this.bytes,
    this.radius = 24,
    this.isSpace = false,
  });

  @override
  Widget build(BuildContext context) {
    final image = Image.memory(
      bytes,
      width: radius * 2,
      height: radius * 2,
      fit: BoxFit.cover,
    );
    if (!isSpace) return ClipOval(child: image);
    return ClipRRect(
      borderRadius: BorderRadius.circular(_spaceCornerRadius(radius)),
      child: image,
    );
  }
}
