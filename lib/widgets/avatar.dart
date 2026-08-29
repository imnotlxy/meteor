import 'dart:async';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Displays a Matrix room or user avatar with a themed initial fallback.
///
/// When a Matrix room avatar URL is provided, the widget asks Rust to fetch a
/// cached thumbnail through the Matrix SDK so authenticated media works without
/// exposing access tokens to Flutter image providers.
class Avatar extends StatefulWidget {
  final String name;
  final String? avatarUrl;
  final String? roomId;
  final PresenceState presenceState;
  final double radius;

  const Avatar({
    super.key,
    required this.name,
    this.avatarUrl,
    this.roomId,
    this.presenceState = PresenceState.unknown,
    this.radius = 24,
  });

  @override
  State<Avatar> createState() => _AvatarState();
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
    final indicatorColor = switch (widget.presenceState) {
      PresenceState.online => Colors.green,
      PresenceState.offline => Colors.grey,
      PresenceState.unknown => null,
    };
    final avatarCircle = _AvatarCircle(
      fallbackInitial: _fallbackInitial,
      radius: widget.radius,
      image: _avatarImage,
    );

    if (indicatorColor == null) {
      return avatarCircle;
    }

    final colorScheme = Theme.of(context).colorScheme;
    return Stack(
      clipBehavior: Clip.none,
      children: [
        avatarCircle,
        Positioned(
          right: 0,
          bottom: 0,
          child: Container(
            width: widget.radius / 2,
            height: widget.radius / 2,
            decoration: BoxDecoration(
              color: indicatorColor,
              shape: BoxShape.circle,
              border: Border.all(
                color: colorScheme.surface,
                width: widget.radius / 12,
              ),
            ),
          ),
        ),
      ],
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

  _AvatarRepository() {
    RoomAvatarResponse.rustSignalStream.listen(_handleRoomAvatarResponse);
    AccountAvatarResponse.rustSignalStream.listen(_handleAccountAvatarResponse);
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

  void request({
    required String? roomId,
    required String avatarUrl,
    required int width,
    required int height,
  }) {
    final avatarKey = buildKey(roomId, avatarUrl);
    if (_cache.containsKey(avatarKey) ||
        _pendingKeys.contains(avatarKey) ||
        _unavailableKeys.contains(avatarKey)) {
      return;
    }

    _pendingKeys.add(avatarKey);
    if (roomId == null) {
      RequestAccountAvatar(
        avatarUrl: avatarUrl,
        width: width,
        height: height,
      ).sendSignalToRust();
      return;
    }

    RequestRoomAvatar(
      roomId: roomId,
      avatarUrl: avatarUrl,
      width: width,
      height: height,
    ).sendSignalToRust();
  }

  void _handleRoomAvatarResponse(dynamic signalPack) {
    final response = signalPack.message;
    _handleAvatarResponse(
      avatarKey: buildKey(response.roomId, response.avatarUrl),
      bytes: response.bytes,
      success: response.success,
    );
  }

  void _handleAccountAvatarResponse(dynamic signalPack) {
    final response = signalPack.message;
    _handleAvatarResponse(
      avatarKey: buildKey(null, response.avatarUrl),
      bytes: response.bytes,
      success: response.success,
    );
  }

  void _handleAvatarResponse({
    required String avatarKey,
    required Object? bytes,
    required bool success,
  }) {
    _pendingKeys.remove(avatarKey);

    final avatarBytes = _avatarBytesFromResponse(bytes);
    if (success && avatarBytes != null) {
      _cache[avatarKey] = avatarBytes;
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

  Uint8List? _avatarBytesFromResponse(Object? bytes) {
    if (bytes == null) {
      return null;
    }
    if (bytes is Uint8List) {
      return bytes;
    }
    if (bytes is List<int>) {
      return Uint8List.fromList(bytes);
    }
    return null;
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
  final String fallbackInitial;
  final double radius;
  final _AvatarImageData? image;

  const _AvatarCircle({
    required this.fallbackInitial,
    required this.radius,
    required this.image,
  });

  @override
  Widget build(BuildContext context) {
    final image = this.image;
    if (image == null) {
      return _buildFallback();
    }

    if (image.looksLikeSvg) {
      return ClipOval(
        child: SvgPicture.memory(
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

    return ClipOval(
      child: Image(
        image: imageProvider,
        width: radius * 2,
        height: radius * 2,
        fit: BoxFit.cover,
        gaplessPlayback: true,
        errorBuilder: (context, error, stackTrace) => _buildFallback(),
      ),
    );
  }

  Widget _buildFallback() {
    return _AvatarFallback(initial: fallbackInitial, radius: radius);
  }
}

class _AvatarFallback extends StatelessWidget {
  final String initial;
  final double radius;

  const _AvatarFallback({required this.initial, required this.radius});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return SizedBox.square(
      dimension: radius * 2,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colorScheme.primaryContainer,
          shape: BoxShape.circle,
        ),
        child: Center(
          child: Text(
            initial,
            style: TextStyle(
              fontSize: radius * 5 / 6,
              fontWeight: FontWeight.bold,
              color: colorScheme.onPrimaryContainer,
            ),
          ),
        ),
      ),
    );
  }
}
