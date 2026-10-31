part of 'chat_room_page.dart';

class _PendingVoiceRecording {
  final String path;
  final String fileName;
  final String mimeType;
  final Duration duration;

  const _PendingVoiceRecording({
    required this.path,
    required this.fileName,
    required this.mimeType,
    required this.duration,
  });
}

class _VoiceRecordingFormat {
  final AudioEncoder encoder;
  final String extension;
  final String mimeType;
  final int bitRate;
  final int sampleRate;

  const _VoiceRecordingFormat({
    required this.encoder,
    required this.extension,
    required this.mimeType,
    required this.bitRate,
    required this.sampleRate,
  });
}

/// Records a voice message in the composer and sends it once the user
/// confirms it.
mixin _ChatRoomVoiceRecording on State<ChatRoomPage> {
  final AudioRecorder _audioRecorder = AudioRecorder();

  bool _isRecordingVoice = false;

  Stopwatch? _voiceRecordingStopwatch;
  String? _voiceRecordingPath;
  _PendingVoiceRecording? _pendingVoiceRecording;

  /// The recording stays in the composer until the send queue has stored it,
  /// so a recording that could not be queued is still there to send again.
  /// Its file belongs to the send until then.
  _PendingVoiceRecording? _queueingVoiceRecording;

  FormattingTextEditingController get _textController;
  FocusNode get _inputFocusNode;
  set _canSend(bool canSend);
  ChatMessage? get _replyingToMessage;
  ChatMessage? get _editingMessage;
  void _returnToLive();
  void _endReplyAfterSending(String? replyToEventId);

  Future<void> _startVoiceRecording() async {
    if (_isRecordingVoice ||
        _editingMessage != null ||
        _textController.text.trim().isNotEmpty ||
        _pendingVoiceRecording != null) {
      return;
    }

    final hasPermission = await _audioRecorder.hasPermission();
    if (!mounted) {
      return;
    }
    if (!hasPermission) {
      showErrorSnackBar(
        context,
        context.l10n.chatRoomMicrophonePermissionRequired,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    try {
      final format = await _preferredVoiceRecordingFormat();
      final tempDir = await getTemporaryDirectory();
      await tempDir.create(recursive: true);
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'voice-$timestamp.${format.extension}';
      final path = '${tempDir.path}/$fileName';
      await _audioRecorder.start(
        RecordConfig(
          encoder: format.encoder,
          bitRate: format.bitRate,
          sampleRate: format.sampleRate,
          numChannels: 1,
          noiseSuppress: true,
          echoCancel: true,
        ),
        path: path,
      );
      if (!mounted) {
        await _audioRecorder.stop();
        unawaited(_deleteFileIfExists(path));
        return;
      }

      setState(() {
        _isRecordingVoice = true;
        _voiceRecordingPath = path;
        _voiceRecordingStopwatch = Stopwatch()..start();
      });
    } catch (error) {
      if (!mounted) {
        return;
      }
      showErrorSnackBar(
        context,
        context.l10n.chatRoomStartRecordingFailed,
        details: '$error',
        kind: ErrorVisibility.essential,
      );
    }
  }

  Future<_VoiceRecordingFormat> _preferredVoiceRecordingFormat() async {
    if (!Platform.isIOS && !Platform.isMacOS) {
      final supportsOpus = await _audioRecorder.isEncoderSupported(
        AudioEncoder.opus,
      );
      if (supportsOpus) {
        return const _VoiceRecordingFormat(
          encoder: AudioEncoder.opus,
          extension: 'ogg',
          mimeType: 'audio/ogg',
          bitRate: 32000,
          sampleRate: 48000,
        );
      }
    }

    return const _VoiceRecordingFormat(
      encoder: AudioEncoder.aacLc,
      extension: 'm4a',
      mimeType: 'audio/mp4',
      bitRate: 64000,
      sampleRate: 44100,
    );
  }

  String _voiceRecordingMimeType(String path) {
    final lowerPath = path.toLowerCase();
    if (lowerPath.endsWith('.ogg') || lowerPath.endsWith('.opus')) {
      return 'audio/ogg';
    }
    return 'audio/mp4';
  }

  Future<void> _finishVoiceRecording({bool discard = false}) async {
    if (!_isRecordingVoice) {
      return;
    }

    final stopwatch = _voiceRecordingStopwatch?..stop();
    final recordedPath = await _audioRecorder.stop();
    final fallbackPath = _voiceRecordingPath;
    final path = recordedPath ?? fallbackPath;
    if (!mounted) {
      if (path != null) {
        unawaited(_deleteFileIfExists(path));
      }
      return;
    }

    setState(() {
      _isRecordingVoice = false;
      _voiceRecordingPath = null;
      _voiceRecordingStopwatch = null;
    });

    if (path == null || discard) {
      if (path != null) {
        unawaited(_deleteFileIfExists(path));
      }
      return;
    }

    final file = File(path);
    final exists = await file.exists();
    final size = exists ? await file.length() : 0;
    final duration = stopwatch?.elapsed ?? Duration.zero;
    if (!mounted) {
      unawaited(_deleteFileIfExists(path));
      return;
    }
    if (!exists || size == 0 || duration < const Duration(milliseconds: 300)) {
      unawaited(_deleteFileIfExists(path));
      showErrorSnackBar(
        context,
        context.l10n.chatRoomRecordingTooShort,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    final pending = _PendingVoiceRecording(
      path: path,
      fileName: path.split(Platform.pathSeparator).last,
      mimeType: _voiceRecordingMimeType(path),
      duration: duration,
    );
    setState(() {
      _pendingVoiceRecording = pending;
      _canSend = true;
    });
  }

  void _clearPendingVoiceRecording() {
    final pending = _pendingVoiceRecording;
    if (pending == null) {
      return;
    }

    _deleteUnqueuedVoiceRecording(pending);
    setState(() {
      _pendingVoiceRecording = null;
      _canSend = _textController.text.trim().isNotEmpty;
    });
    _inputFocusNode.requestFocus();
  }

  void _deleteUnqueuedVoiceRecording(_PendingVoiceRecording recording) {
    if (!identical(recording, _queueingVoiceRecording)) {
      unawaited(_deleteFileIfExists(recording.path));
    }
  }

  Future<void> _sendPendingVoiceRecording() async {
    final pending = _pendingVoiceRecording;
    if (pending == null || identical(_queueingVoiceRecording, pending)) {
      return;
    }

    final replyToEventId = _replyingToMessage?.eventId;
    final failureMessage = context.l10n.chatRoomSendRecordingFailed;
    _returnToLive();
    _queueingVoiceRecording = pending;
    try {
      await Hub.sendAudio(
        roomId: widget.roomId,
        threadRootEventId: widget.threadRootEventId,
        fileName: pending.fileName,
        mimeType: pending.mimeType,
        sourcePath: pending.path,
        durationMillis: pending.duration.inMilliseconds,
        replyToEventId: replyToEventId,
      );
    } on HubException catch (error) {
      if (mounted) {
        showHubErrorSnackBar(context, failureMessage, error);
      }
      return;
    } finally {
      _queueingVoiceRecording = null;
    }
    unawaited(_deleteFileIfExists(pending.path));
    if (!mounted || !identical(_pendingVoiceRecording, pending)) {
      return;
    }
    setState(() {
      _pendingVoiceRecording = null;
      _canSend = _textController.text.trim().isNotEmpty;
    });
    _endReplyAfterSending(replyToEventId);
    _inputFocusNode.requestFocus();
  }

  void _discardPendingVoiceRecording() {
    final pendingVoiceRecording = _pendingVoiceRecording;
    if (pendingVoiceRecording != null) {
      _deleteUnqueuedVoiceRecording(pendingVoiceRecording);
    }
    _pendingVoiceRecording = null;
  }

  Future<void> _deleteFileIfExists(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }
}
