import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:meteor/services/keyed_listeners.dart';
import 'package:meteor/services/media_byte_cache.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/user_presence.dart';

/// Displays a Matrix room or user avatar with a themed initial fallback.
///
/// When a Matrix room avatar URL is provided, the widget asks Rust to fetch a
/// cached thumbnail so authenticated media works without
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

  /// Replaces the avatar download where no account runs to ask, as in the
  /// share extension.
  static set fetcher(AvatarFetcher fetcher) =>
      _AvatarState._avatarRepository.fetcher = fetcher;

  /// Replaces the avatar download so widget tests can run without Rust;
  /// `null` brings back the download from Rust.
  @visibleForTesting
  static set fetcherForTesting(AvatarFetcher? fetcher) =>
      _AvatarState._avatarRepository.fetcher =
          fetcher ?? _AvatarRepository._fetchFromHub;
}

class _AvatarState extends State<Avatar> {
  static const Duration _deferredAvatarRetryDelay = Duration(milliseconds: 250);
  static final _AvatarRepository _avatarRepository = _AvatarRepository();

  Timer? _deferredAvatarRetryTimer;
  KeyedSubscription? _avatarKeySubscription;
  _AvatarImageData? _avatarImage;
  String? _activeAvatarKey;
  String _fallbackInitial = '?';

  @override
  void initState() {
    super.initState();
    _fallbackInitial = avatarInitial(widget.name);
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
      _fallbackInitial = avatarInitial(widget.name);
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

    final avatarKey = avatarCacheKey(roomId, avatarUrl);
    _watchAvatarKey(avatarKey);
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final imageCacheSize = (widget.radius * 2 * devicePixelRatio).ceil();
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
      size: imageCacheSize,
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

    // Also how a failed avatar hears it may download again.
    _syncAvatarRequest(scheduleBuild: true);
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
}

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

/// Avatars in the shared [MediaByteCache], keyed by room (or account) and
/// URL. Each key keeps the largest copy fetched so far and is fetched again
/// when shown bigger, e.g. a list avatar later opened in a profile page.
class _AvatarRepository {
  final MediaByteCache _cache = MediaByteCache.instance;
  AvatarFetcher fetcher = _fetchFromHub;

  /// Decoding setup per downloaded copy and display size, so rebuilding an
  /// avatar reuses the same [ImageProvider] and keeps its decoded frame.
  final Expando<Map<int, _AvatarImageData>> _imageDataByBytes =
      Expando<Map<int, _AvatarImageData>>();
  final Expando<bool> _svgByBytes = Expando<bool>();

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

  /// The largest copy cached so far, which a smaller avatar scales down.
  _AvatarImageData? cachedImageFor(String avatarKey, int imageCacheSize) {
    final bytes = _cache.bestAvailableBytesFor(avatarKey);
    if (bytes == null) {
      return null;
    }
    final looksLikeSvg = _looksLikeSvg(bytes);
    return (_imageDataByBytes[bytes] ??=
        <int, _AvatarImageData>{})[imageCacheSize] ??= _AvatarImageData(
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

  /// Whether the cached copy, if any, is too small for [size] pixels.
  bool needsLargerCopy(String avatarKey, int size) =>
      _cache.cachedBytesFor(avatarKey, minLongSide: size) == null;

  bool isUnavailable(String avatarKey) => _cache.isUnavailable(avatarKey);

  KeyedSubscription watch(String avatarKey, VoidCallback listener) =>
      _cache.watch(avatarKey, listener);

  Future<void> request({
    required String? roomId,
    required String avatarUrl,
    required int size,
  }) {
    return _cache.request(
      avatarCacheKey(roomId, avatarUrl),
      longSide: size,
      coversEverySize: _looksLikeSvg,
      fetch: ({required refetch}) => fetcher(
        roomId: roomId,
        avatarUrl: avatarUrl,
        width: size,
        height: size,
      ),
    );
  }

  bool _looksLikeSvg(Uint8List bytes) {
    return _svgByBytes[bytes] ??= () {
      final sampleLength = bytes.length < 512 ? bytes.length : 512;
      final sample = String.fromCharCodes(
        bytes,
        0,
        sampleLength,
      ).trimLeft().replaceFirst('\uFEFF', '').toLowerCase();
      return sample.startsWith('<svg') ||
          sample.startsWith('<?xml') && sample.contains('<svg');
    }();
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

/// Initial on a tonal container picked from the name.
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
    final (background, foreground) = avatarFallbackTones(
      Theme.of(context).colorScheme,
      name,
    );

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

/// The background and the color of the initial on an avatar without a
/// picture, picked from [name] among the theme's tonal containers, so that
/// neighbouring rooms and senders are easier to tell apart.
(Color, Color) avatarFallbackTones(ColorScheme colors, String name) {
  final tones = [
    (colors.primaryContainer, colors.onPrimaryContainer),
    (colors.secondaryContainer, colors.onSecondaryContainer),
    (colors.tertiaryContainer, colors.onTertiaryContainer),
  ];
  final nameHash = name.codeUnits.fold(0, (hash, unit) => hash * 31 + unit);
  return tones[nameHash.abs() % tones.length];
}

/// The letter an avatar without a picture shows for [name].
String avatarInitial(String name) =>
    name.isNotEmpty ? name.characters.first.toUpperCase() : '?';
