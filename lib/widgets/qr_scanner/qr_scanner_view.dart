import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/native/qr_decoder.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor/widgets/status_view.dart';

/// A live camera preview that hands each QR code it reads to [onScanned],
/// one at a time, and lets go of the camera once a code is taken.
///
/// A code turned away leaves the camera running, so the picture stays and
/// the user can aim at another code; the same code read again is not handed
/// on, as nothing about it changed.
///
/// It tells the user when there is no picture and why: access refused, no
/// camera, the camera in use elsewhere, or none usable here. With several
/// cameras it can switch between them. While the app is in the background
/// the camera is closed, for other applications to have, and opened again
/// when the app comes back.
class QrScannerView extends StatefulWidget {
  const QrScannerView({
    required this.onScanned,
    this.notice,
    this.backend,
    super.key,
  });

  /// Answers whether the code was taken; while it is being answered,
  /// further codes wait.
  final Future<bool> Function(ScannedQrCode code) onScanned;

  /// Laid over the bottom of the picture, beside the camera switch, so that
  /// it comes and goes without changing the view's size.
  final Widget? notice;

  /// The platform's own unless given, as by tests.
  final QrCameraBackend? backend;

  @override
  State<QrScannerView> createState() => _QrScannerViewState();
}

sealed class _ScannerState {
  const _ScannerState();
}

final class _Starting extends _ScannerState {
  const _Starting();
}

final class _Previewing extends _ScannerState {
  final int textureId;
  final QrCameraStarted picture;

  const _Previewing(this.textureId, this.picture);
}

final class _Problem extends _ScannerState {
  final QrCameraProblem problem;
  final VoidCallback? openAccessSettings;

  const _Problem(this.problem, {this.openAccessSettings});
}

final class _Scanned extends _ScannerState {
  const _Scanned();
}

class _QrScannerViewState extends State<QrScannerView> {
  late final QrCameraBackend _backend =
      widget.backend ?? QrCameraBackend.forPlatform();
  late final AppLifecycleListener _lifecycle;

  _ScannerState _state = const _Starting();

  /// What [_cameras] were found by, which they are opened from. Held only
  /// while the view may still open a camera: inside Flatpak it keeps the
  /// portal's PipeWire remote, or the user's permission prompt, open.
  QrCameraLookup? _lookup;
  List<QrCamera> _cameras = const [];
  int _cameraIndex = 0;

  /// The camera chosen, kept across lookups as their ids differ.
  String? _cameraName;
  QrCameraSession? _session;
  StreamSubscription<QrCameraEvent>? _events;
  StreamSubscription<ScannedQrCode>? _codes;
  bool _inBackground = false;

  /// The code [QrScannerView.onScanned] is answering.
  ScannedQrCode? _checking;

  /// The code read last while [_checking], handed on once that is answered,
  /// as the decoder reports a code only when it differs from the one before.
  ScannedQrCode? _readMeanwhile;

  Uint8List? _turnedAway;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: _lifecycleChanged);
    unawaited(_listCameras());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _closeSession();
    _releaseCameras();
    super.dispose();
  }

  Future<void> _listCameras() async {
    _releaseCameras();
    final lookup = _backend.listCameras();
    _lookup = lookup;
    _setState(const _Starting());
    final found = await lookup.listing;
    if (!mounted || _lookup != lookup) {
      return;
    }
    final problem =
        found.problem ??
        (found.cameras.isEmpty ? QrCameraProblem.noCamera : null);
    if (problem != null) {
      _releaseCameras();
      _setState(
        _Problem(problem, openAccessSettings: found.openAccessSettings),
      );
      return;
    }
    _cameras = found.cameras;
    _cameraIndex = max(
      0,
      _cameras.indexWhere((camera) => camera.name == _cameraName),
    );
    _openCamera();
  }

  void _releaseCameras() {
    _lookup?.release();
    _lookup = null;
    _cameras = const [];
  }

  void _openCamera() {
    _closeSession();
    final lookup = _lookup;
    if (lookup == null || _inBackground || _state is _Scanned) {
      return;
    }
    final camera = _cameras[_cameraIndex];
    _cameraName = camera.name;
    final session = lookup.open(camera);
    _session = session;
    _setState(const _Starting());
    _events = session.events.listen((event) {
      switch (event) {
        case QrCameraStarted():
          final textureId = session.textureId;
          _setState(
            textureId == null
                ? const _Problem(QrCameraProblem.unavailable)
                : _Previewing(textureId, event),
          );
        case QrCameraFailed(:final problem, :final openAccessSettings):
          _closeSession();
          _setState(_Problem(problem, openAccessSettings: openAccessSettings));
      }
    });
    _codes = session.codes.listen((code) => unawaited(_scanned(code)));
  }

  Future<void> _scanned(ScannedQrCode code) async {
    if (_state is _Scanned) {
      return;
    }
    if (_checking != null) {
      _readMeanwhile = code;
      return;
    }
    if (_turnedAway case final turnedAway?
        when listEquals(turnedAway, code.bytes)) {
      return;
    }
    _checking = code;
    final taken = await widget.onScanned(code);
    _checking = null;
    if (!mounted) {
      return;
    }
    if (taken) {
      _closeSession();
      _releaseCameras();
      _setState(const _Scanned());
      return;
    }
    _turnedAway = code.bytes;
    final next = _readMeanwhile;
    _readMeanwhile = null;
    if (next != null) {
      await _scanned(next);
    }
  }

  void _closeSession() {
    unawaited(_events?.cancel());
    unawaited(_codes?.cancel());
    _events = null;
    _codes = null;
    _session?.close();
    _session = null;
  }

  void _setState(_ScannerState state) {
    if (mounted) {
      setState(() => _state = state);
    }
  }

  void _lifecycleChanged(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden ||
          AppLifecycleState.paused ||
          AppLifecycleState.detached:
        if (_inBackground) {
          return;
        }
        _inBackground = true;
        _closeSession();
        _releaseCameras();
      case AppLifecycleState.resumed:
        if (!_inBackground) {
          return;
        }
        _inBackground = false;
        _retry();
      case AppLifecycleState.inactive:
        break;
    }
  }

  /// Opens the camera again when another application had it, and otherwise
  /// looks for the cameras again: access may have been granted or a camera
  /// plugged in since, the cameras were let go of in the background, or the
  /// one that failed was unplugged and is back as another device.
  void _retry() {
    final state = _state;
    if (state is _Scanned) {
      return;
    }
    final cameraInUse =
        state is _Problem && state.problem == QrCameraProblem.busy;
    if (_cameras.isEmpty || !cameraInUse) {
      unawaited(_listCameras());
    } else {
      _openCamera();
    }
  }

  void _switchCamera() {
    _cameraIndex = (_cameraIndex + 1) % _cameras.length;
    _openCamera();
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final content = switch (_state) {
      _Starting() => Center(
        child: CircularProgressIndicator(
          semanticsLabel: l10n.qrScannerStarting,
        ),
      ),
      _Previewing(:final textureId, :final picture) => _Preview(
        textureId: textureId,
        picture: picture,
      ),
      _Problem(:final problem, :final openAccessSettings) => _ProblemView(
        problem: problem,
        onRetry: problem == QrCameraProblem.unavailable ? null : _retry,
        onOpenSettings: openAccessSettings,
      ),
      _Scanned() => StatusView(
        icon: Icons.check_circle_outline_rounded,
        title: l10n.qrScannerScanned,
      ),
    };
    final canSwitch =
        _cameras.length > 1 && _state is! _Scanned && !_inBackground;
    return ColoredBox(
      color: colorScheme.surfaceContainerHighest,
      child: Stack(
        fit: StackFit.expand,
        children: [
          content,
          if (canSwitch || widget.notice != null)
            Positioned(
              left: 12,
              right: 12,
              bottom: 12,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                spacing: 8,
                children: [
                  Expanded(child: widget.notice ?? const SizedBox.shrink()),
                  if (canSwitch)
                    IconButton.filledTonal(
                      tooltip: l10n.qrScannerSwitchCamera,
                      onPressed: _switchCamera,
                      icon: const Icon(Icons.cameraswitch_outlined),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// The camera's picture, filling the view, with a hint to aim it.
class _Preview extends StatelessWidget {
  const _Preview({required this.textureId, required this.picture});

  final int textureId;
  final QrCameraStarted picture;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final frameSize = picture.frameSize;
    return Stack(
      fit: StackFit.expand,
      children: [
        ClipRect(
          child: FittedBox(
            fit: BoxFit.cover,
            child: SizedBox.fromSize(
              size: frameSize.isEmpty ? const Size(4, 3) : frameSize,
              child: Transform.flip(
                flipX: picture.mirrored,
                child: RotatedBox(
                  quarterTurns: picture.quarterTurns,
                  child: Texture(textureId: textureId),
                ),
              ),
            ),
          ),
        ),
        Align(
          alignment: Alignment.topCenter,
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colorScheme.inverseSurface,
                borderRadius: BorderRadius.circular(16),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Text(
                  context.l10n.qrScannerHint,
                  style: TextStyle(color: colorScheme.onInverseSurface),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _ProblemView extends StatelessWidget {
  const _ProblemView({
    required this.problem,
    required this.onRetry,
    required this.onOpenSettings,
  });

  final QrCameraProblem problem;
  final VoidCallback? onRetry;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final (icon, title, message) = switch (problem) {
      QrCameraProblem.permissionDenied => (
        Icons.no_photography_outlined,
        l10n.qrScannerPermissionDenied,
        l10n.qrScannerPermissionDeniedHint,
      ),
      QrCameraProblem.noCamera => (
        Icons.videocam_off_outlined,
        l10n.qrScannerNoCamera,
        l10n.qrScannerNoCameraHint,
      ),
      QrCameraProblem.busy => (
        Icons.videocam_off_outlined,
        l10n.qrScannerBusy,
        l10n.qrScannerBusyHint,
      ),
      QrCameraProblem.unavailable => (
        Icons.no_photography_outlined,
        l10n.qrScannerUnavailable,
        l10n.qrScannerUnavailableHint,
      ),
      QrCameraProblem.failed => (
        Icons.error_outline_rounded,
        l10n.qrScannerFailed,
        l10n.qrScannerFailedHint,
      ),
    };
    return StatusView.error(
      icon: icon,
      title: title,
      message: message,
      onRetry: onRetry,
      secondaryAction: onOpenSettings == null
          ? null
          : OutlinedButton.icon(
              onPressed: onOpenSettings,
              icon: const Icon(Icons.settings_outlined),
              label: Text(l10n.qrScannerOpenSettings),
            ),
    );
  }
}
