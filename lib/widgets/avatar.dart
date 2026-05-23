import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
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
  static final Map<String, Uint8List> _avatarCache = <String, Uint8List>{};
  static final Set<String> _pendingAvatarKeys = <String>{};
  static final Set<String> _unavailableAvatarKeys = <String>{};

  late final StreamSubscription _avatarSubscription;
  Timer? _deferredAvatarRetryTimer;
  Uint8List? _avatarBytes;
  String? _activeAvatarKey;
  int? _imageCacheSize;

  @override
  void initState() {
    super.initState();
    _avatarSubscription = RoomAvatarResponse.rustSignalStream.listen(
      _handleAvatarResponse,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAvatarRequest();
  }

  @override
  void didUpdateWidget(covariant Avatar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.roomId != widget.roomId ||
        oldWidget.avatarUrl != widget.avatarUrl ||
        oldWidget.radius != widget.radius) {
      _deferredAvatarRetryTimer?.cancel();
      _syncAvatarRequest();
    }
  }

  @override
  void dispose() {
    _deferredAvatarRetryTimer?.cancel();
    _avatarSubscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final indicatorColor = switch (widget.presenceState) {
      PresenceState.online => Colors.green,
      PresenceState.offline => Colors.grey,
      PresenceState.unknown => null,
    };

    return Stack(
      clipBehavior: Clip.none,
      children: [
        _AvatarCircle(
          name: widget.name,
          radius: widget.radius,
          imageBytes: _avatarBytes,
          imageCacheSize: _imageCacheSize,
        ),
        if (indicatorColor != null)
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

  void _syncAvatarRequest() {
    final avatarUrl = widget.avatarUrl;
    final roomId = widget.roomId;
    if (avatarUrl == null || avatarUrl.isEmpty || roomId == null) {
      _activeAvatarKey = null;
      if (_avatarBytes != null && mounted) {
        setState(() {
          _avatarBytes = null;
        });
      }
      return;
    }

    final avatarKey = _buildAvatarKey(roomId, avatarUrl);
    _activeAvatarKey = avatarKey;
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    final imageCacheSize = (widget.radius * 2 * devicePixelRatio).ceil();
    _imageCacheSize = imageCacheSize;
    final cachedBytes = _avatarCache[avatarKey];
    if (cachedBytes != null) {
      if (_avatarBytes != cachedBytes && mounted) {
        setState(() {
          _avatarBytes = cachedBytes;
        });
      }
      return;
    }

    if (_avatarBytes != null && mounted) {
      setState(() {
        _avatarBytes = null;
      });
    }

    if (_pendingAvatarKeys.contains(avatarKey) ||
        _unavailableAvatarKeys.contains(avatarKey)) {
      return;
    }

    if (Scrollable.recommendDeferredLoadingForContext(context)) {
      _scheduleDeferredAvatarRetry();
      return;
    }

    _pendingAvatarKeys.add(avatarKey);
    RequestRoomAvatar(
      roomId: roomId,
      avatarUrl: avatarUrl,
      width: imageCacheSize,
      height: imageCacheSize,
    ).sendSignalToRust();
  }

  void _scheduleDeferredAvatarRetry() {
    if (_deferredAvatarRetryTimer?.isActive ?? false) {
      return;
    }

    _deferredAvatarRetryTimer = Timer(_deferredAvatarRetryDelay, () {
      if (mounted) {
        _syncAvatarRequest();
      }
    });
  }

  void _handleAvatarResponse(dynamic signalPack) {
    final response = signalPack.message;
    final avatarKey = _buildAvatarKey(response.roomId, response.avatarUrl);
    _pendingAvatarKeys.remove(avatarKey);

    final bytes = _avatarBytesFromResponse(response.bytes);
    if (response.success && bytes != null) {
      _avatarCache[avatarKey] = bytes;
    } else if (response.success) {
      _unavailableAvatarKeys.add(avatarKey);
    }

    if (!mounted || _activeAvatarKey != avatarKey) {
      return;
    }

    setState(() {
      _avatarBytes = bytes;
    });
  }

  String _buildAvatarKey(String roomId, String avatarUrl) {
    return '$roomId|$avatarUrl';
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
}

class _AvatarCircle extends StatelessWidget {
  final String name;
  final double radius;
  final Uint8List? imageBytes;
  final int? imageCacheSize;

  const _AvatarCircle({
    required this.name,
    required this.radius,
    required this.imageBytes,
    required this.imageCacheSize,
  });

  @override
  Widget build(BuildContext context) {
    final fallback = _AvatarFallback(name: name, radius: radius);
    final bytes = imageBytes;
    if (bytes == null) {
      return fallback;
    }

    return ClipOval(
      child: _looksLikeSvg(bytes)
          ? SvgPicture.memory(
              bytes,
              width: radius * 2,
              height: radius * 2,
              fit: BoxFit.cover,
              placeholderBuilder: (context) => fallback,
              errorBuilder: (context, error, stackTrace) => fallback,
            )
          : Image(
              image: ResizeImage(
                MemoryImage(bytes),
                width: imageCacheSize,
                height: imageCacheSize,
              ),
              width: radius * 2,
              height: radius * 2,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (context, error, stackTrace) => fallback,
            ),
    );
  }

  bool _looksLikeSvg(Uint8List bytes) {
    final sampleLength = bytes.length < 512 ? bytes.length : 512;
    final sample = String.fromCharCodes(
      bytes.take(sampleLength),
    ).trimLeft().replaceFirst('\uFEFF', '').toLowerCase();
    return sample.startsWith('<svg') ||
        sample.startsWith('<?xml') && sample.contains('<svg');
  }
}

class _AvatarFallback extends StatelessWidget {
  final String name;
  final double radius;

  const _AvatarFallback({required this.name, required this.radius});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final initial = name.isNotEmpty ? name.characters.first.toUpperCase() : '?';

    return CircleAvatar(
      radius: radius,
      backgroundColor: colorScheme.primaryContainer,
      child: Text(
        initial,
        style: TextStyle(
          fontSize: radius * 5 / 6,
          fontWeight: FontWeight.bold,
          color: colorScheme.onPrimaryContainer,
        ),
      ),
    );
  }
}
