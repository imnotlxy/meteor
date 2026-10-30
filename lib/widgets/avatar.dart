import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:meteor/services/account_session.dart';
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
    if (cachedImage != null) {
      _updateAvatarImage(cachedImage, scheduleBuild: scheduleBuild);
      return;
    }

    if (_avatarRepository.isUnavailable(avatarKey)) {
      _updateAvatarImage(null, scheduleBuild: scheduleBuild);
      return;
    }

    _updateAvatarImage(null, scheduleBuild: scheduleBuild);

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

class _AvatarRepository {
  final Map<String, Uint8List> _cache = <String, Uint8List>{};
  final Map<String, bool> _svgCache = <String, bool>{};
  final Map<String, Map<int, _AvatarImageData>> _imageDataCache =
      <String, Map<int, _AvatarImageData>>{};
  final Set<String> _pendingKeys = <String>{};
  final Set<String> _unavailableKeys = <String>{};
  final Map<String, Set<_AvatarChangeListener>> _listeners =
      <String, Set<_AvatarChangeListener>>{};

  void clear() {
    _cache.clear();
    _svgCache.clear();
    _imageDataCache.clear();
    _pendingKeys.clear();
    _unavailableKeys.clear();
  }

  String buildKey(String? roomId, String avatarUrl) {
    return '${roomId ?? 'account'}|$avatarUrl';
  }

  _AvatarImageData? cachedImageFor(String avatarKey, int imageCacheSize) {
    final bytes = _cache[avatarKey];
    if (bytes == null) {
      return null;
    }

    final imageDataBySize = _imageDataCache[avatarKey] ??=
        <int, _AvatarImageData>{};
    return imageDataBySize[imageCacheSize] ??= _buildImageData(
      avatarKey,
      bytes,
      imageCacheSize,
    );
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
    if (_cache.containsKey(avatarKey) ||
        _pendingKeys.contains(avatarKey) ||
        _unavailableKeys.contains(avatarKey)) {
      return;
    }

    _pendingKeys.add(avatarKey);
    final session = AccountSession.current;
    Uint8List? bytes;
    var success = true;
    try {
      bytes = roomId == null
          ? await Hub.accountAvatar(
              avatarUrl: avatarUrl,
              width: width,
              height: height,
            )
          : await Hub.roomAvatar(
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
    _pendingKeys.remove(avatarKey);

    if (success && bytes != null && bytes.isNotEmpty) {
      _cache[avatarKey] = bytes;
      _svgCache.remove(avatarKey);
      _imageDataCache.remove(avatarKey);
    } else if (success) {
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

  _AvatarImageData _buildImageData(
    String avatarKey,
    Uint8List bytes,
    int imageCacheSize,
  ) {
    final looksLikeSvg = _svgCache[avatarKey] ??= _looksLikeSvg(bytes);
    return _AvatarImageData(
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

  bool _looksLikeSvg(Uint8List bytes) {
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

  const AvatarPlaceholder({super.key, this.radius = 24});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return SizedBox.square(
      dimension: radius * 2,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.surfaceContainerHighest,
          shape: BoxShape.circle,
        ),
        child: Icon(
          Icons.person_rounded,
          size: radius * 1.2,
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
