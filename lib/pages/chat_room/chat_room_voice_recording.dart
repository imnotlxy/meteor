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

/// How a running recording is held: [holding] ends with the press that
/// started it, [locked] goes on hands free until the user decides.
enum _VoiceRecordingStage { idle, holding, locked }

/// How a recording is to end, in rising order of precedence: asked for
/// several times while it stops, the strongest wish wins.
enum _VoiceRecordingEnd { keep, send, discard }

/// Holds up a join that has finished, for tests to act in that moment.
@visibleForTesting
Future<void>? voiceJoinGateForTesting;

/// Records a voice message in the composer and sends it once the user
/// confirms it.
///
/// Pausing finishes the running segment, which makes it the pending recording
/// the composer can play, send or clear, and frees the microphone. Continuing
/// records a new segment that is joined onto it when that one ends. Neither
/// survives the page: leaving the chat, which switching accounts does too,
/// discards them. On phones going to the background pauses, because the system
/// cuts off the microphone there and the recording would go on in silence.
///
/// Continuing moves the pending recording to [_continuedVoiceRecording] before
/// anything asynchronous happens, and every ending goes through
/// [_requestVoiceRecordingEnd], so the files of a recording have one owner
/// while the recorder starts and stops.
mixin _ChatRoomVoiceRecording on State<ChatRoomPage> {
  /// Below this a press was a tap rather than something said.
  static const _shortestVoiceSegment = Duration(milliseconds: 300);

  final AudioRecorder _audioRecorder = AudioRecorder();

  _VoiceRecordingStage _voiceRecordingStage = _VoiceRecordingStage.idle;
  bool get _isRecordingVoice =>
      _voiceRecordingStage != _VoiceRecordingStage.idle;

  bool _isStartingVoiceRecording = false;
  bool _lockOnceVoiceRecordingStarted = false;

  /// What the user wants from the recording that is starting or stopping.
  _VoiceRecordingEnd? _voiceRecordingEnd;

  /// The one stop under way, which every ending shares.
  Future<void>? _voiceRecordingStop;

  /// How far the pressing finger went, toward cancelling and toward locking.
  final ValueNotifier<Offset> _voiceSlide = ValueNotifier(Offset.zero);

  late final AppLifecycleListener _voiceLifecycle;

  Stopwatch? _voiceRecordingStopwatch;
  String? _voiceRecordingPath;

  /// What the running segment continues; back in the composer if the segment
  /// comes to nothing.
  _PendingVoiceRecording? _continuedVoiceRecording;
  _PendingVoiceRecording? _pendingVoiceRecording;

  /// The recording stays in the composer until the send queue has stored it,
  /// so a recording that could not be queued is still there to send again.
  /// Its file belongs to the send until then.
  _PendingVoiceRecording? _queueingVoiceRecording;

  FormattingTextEditingController get _textController;
  FocusNode get _inputFocusNode;
  ChatMessage? get _replyingToMessage;
  ChatMessage? get _editingMessage;
  void _returnToLive();
  void _endReplyAfterSending(String? replyToEventId);

  _VoiceComposer get _voiceComposer => _VoiceComposer(
    stage: _voiceRecordingStage,
    pending: _pendingVoiceRecording,
    slide: _voiceSlide,
    elapsed: _voiceRecordingElapsed,
    onStart: _startVoiceRecording,
    onFinish: _finishVoiceRecording,
    onLock: _lockVoiceRecording,
    onResume: _resumeVoiceRecording,
    onClearPending: _clearPendingVoiceRecording,
  );

  @override
  void initState() {
    super.initState();
    _voiceLifecycle = AppLifecycleListener(
      onHide: _pauseVoiceRecordingOnPhones,
    );
  }

  void _pauseVoiceRecordingOnPhones() {
    final isPhone =
        defaultTargetPlatform == TargetPlatform.android ||
        defaultTargetPlatform == TargetPlatform.iOS;
    if (isPhone) {
      unawaited(_finishVoiceRecording());
    }
  }

  Duration _voiceRecordingElapsed() =>
      (_continuedVoiceRecording?.duration ?? Duration.zero) +
      (_voiceRecordingStopwatch?.elapsed ?? Duration.zero);

  Future<void> _startVoiceRecording({required bool locked}) async {
    if (_isRecordingVoice ||
        _isStartingVoiceRecording ||
        _editingMessage != null ||
        _textController.text.trim().isNotEmpty ||
        _pendingVoiceRecording != null) {
      return;
    }
    await _startVoiceSegment(
      stage: locked
          ? _VoiceRecordingStage.locked
          : _VoiceRecordingStage.holding,
    );
  }

  Future<void> _resumeVoiceRecording() async {
    final pending = _pendingVoiceRecording;
    if (pending == null ||
        _isStartingVoiceRecording ||
        identical(pending, _queueingVoiceRecording)) {
      return;
    }
    final playback = _MessageAudioPlaybackController.instance;
    if (playback.snapshot.value.activeKey ==
        _pendingVoicePlaybackKey(pending.path)) {
      playback.stop();
    }
    await _startVoiceSegment(
      stage: _VoiceRecordingStage.locked,
      continuing: pending,
    );
  }

  Future<void> _startVoiceSegment({
    required _VoiceRecordingStage stage,
    _PendingVoiceRecording? continuing,
  }) async {
    _isStartingVoiceRecording = true;
    _lockOnceVoiceRecordingStarted = false;
    _voiceRecordingEnd = null;
    if (continuing != null) {
      setState(() {
        _voiceRecordingStage = stage;
        _continuedVoiceRecording = continuing;
        _pendingVoiceRecording = null;
      });
    }

    var isRunning = false;
    try {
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
      } else if (_voiceRecordingEnd == null) {
        // Answering the permission prompt takes the finger off the button,
        // which is why an ending may have been asked for by now.
        isRunning = await _startVoiceRecorder(stage);
        if (!mounted) {
          return;
        }
      }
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
    } finally {
      _isStartingVoiceRecording = false;
    }

    if (!isRunning) {
      await _requestVoiceRecordingEnd(
        _voiceRecordingEnd ?? _VoiceRecordingEnd.keep,
      );
      return;
    }
    if (_lockOnceVoiceRecordingStarted) {
      _lockVoiceRecording();
    }
    if (_voiceRecordingEnd case final end?) {
      await _requestVoiceRecordingEnd(end);
    }
  }

  Future<bool> _startVoiceRecorder(_VoiceRecordingStage stage) async {
    final format = await _preferredVoiceRecordingFormat();
    final path = await _newVoiceRecordingPath(format.extension);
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
      return false;
    }

    setState(() {
      _voiceRecordingStage = stage;
      _voiceRecordingPath = path;
      _voiceRecordingStopwatch = Stopwatch()..start();
    });
    return true;
  }

  Future<String> _newVoiceRecordingPath(String extension) async {
    final tempDir = await getTemporaryDirectory();
    await tempDir.create(recursive: true);
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    return '${tempDir.path}/voice-$timestamp.$extension';
  }

  void _lockVoiceRecording() {
    if (_isStartingVoiceRecording) {
      _lockOnceVoiceRecordingStarted = true;
      return;
    }
    if (_voiceRecordingStage != _VoiceRecordingStage.holding) {
      return;
    }
    _voiceSlide.value = Offset.zero;
    setState(() => _voiceRecordingStage = _VoiceRecordingStage.locked);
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

  Future<void> _finishVoiceRecording({bool discard = false}) =>
      _requestVoiceRecordingEnd(
        discard ? _VoiceRecordingEnd.discard : _VoiceRecordingEnd.keep,
      );

  Future<void> _finishAndSendVoiceRecording() =>
      _requestVoiceRecordingEnd(_VoiceRecordingEnd.send);

  /// While the recorder starts, this leaves [end] for when it has. While it
  /// stops, [end] joins the stop under way, so that cancelling still cancels
  /// a recording that was on its way to the preview or to being sent.
  Future<void> _requestVoiceRecordingEnd(_VoiceRecordingEnd end) async {
    final requested = _voiceRecordingEnd;
    if (requested == null || end.index > requested.index) {
      _voiceRecordingEnd = end;
    }
    if (_isStartingVoiceRecording) {
      return;
    }
    if (!_isRecordingVoice) {
      _voiceRecordingEnd = null;
      return;
    }
    await (_voiceRecordingStop ??= _stopVoiceRecording().whenComplete(() {
      _voiceRecordingStop = null;
      _voiceRecordingEnd = null;
    }));
  }

  bool get _isDiscardingVoiceRecording =>
      _voiceRecordingEnd == _VoiceRecordingEnd.discard;

  Future<void> _stopVoiceRecording() async {
    final stopwatch = _voiceRecordingStopwatch?..stop();
    final startedPath = _voiceRecordingPath;
    final recordedPath = startedPath == null
        ? null
        : await _audioRecorder.stop();
    final path = recordedPath ?? startedPath;
    if (!mounted) {
      if (path != null) {
        unawaited(_deleteFileIfExists(path));
      }
      return;
    }

    final continued = _continuedVoiceRecording;
    if (path == null) {
      await _concludeVoiceRecording(continued);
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
    final isTooShort = !exists || size == 0 || duration < _shortestVoiceSegment;
    if (isTooShort || _isDiscardingVoiceRecording) {
      if (continued == null && !_isDiscardingVoiceRecording) {
        showErrorSnackBar(
          context,
          context.l10n.chatRoomRecordingTooShort,
          kind: ErrorVisibility.essential,
        );
      }
      await _deleteFileIfExists(path);
      if (!mounted) {
        return;
      }
      await _concludeVoiceRecording(continued);
      return;
    }

    final segment = _PendingVoiceRecording(
      path: path,
      fileName: path.split(Platform.pathSeparator).last,
      mimeType: _voiceRecordingMimeType(path),
      duration: duration,
    );
    final finished = continued == null
        ? segment
        : await _joinVoiceSegment(continued, segment);
    if (!mounted) {
      unawaited(_deleteFileIfExists(finished.path));
      return;
    }
    await _concludeVoiceRecording(finished);
  }

  /// Does what the user wants by now with [finished], everything that is left
  /// of the recording.
  Future<void> _concludeVoiceRecording(_PendingVoiceRecording? finished) async {
    final end = _voiceRecordingEnd;
    _voiceRecordingEnd = null;
    if (end == _VoiceRecordingEnd.discard) {
      if (finished != null) {
        _deleteUnqueuedVoiceRecording(finished);
      }
      // A press never had the keyboard up, and must not bring it up now.
      final wasLocked = _voiceRecordingStage == _VoiceRecordingStage.locked;
      _showFinishedVoiceRecording(null);
      if (wasLocked) {
        _inputFocusNode.requestFocus();
      }
      return;
    }
    _showFinishedVoiceRecording(finished);
    if (end == _VoiceRecordingEnd.send) {
      await _sendPendingVoiceRecording();
    }
  }

  /// Leaves the recording stage for the composer showing [pending], in one
  /// step so that the text field does not flash up in between.
  void _showFinishedVoiceRecording(_PendingVoiceRecording? pending) {
    _voiceSlide.value = Offset.zero;
    setState(() {
      _voiceRecordingStage = _VoiceRecordingStage.idle;
      _voiceRecordingPath = null;
      _voiceRecordingStopwatch = null;
      _continuedVoiceRecording = null;
      _pendingVoiceRecording = pending;
    });
  }

  /// Keeps what was there before when the segment cannot be joined on, which
  /// takes the recording changing format under way, such as a headset with
  /// another sample rate.
  /// Returns once the files it replaced are gone, so that the composer never
  /// shows a recording while what it replaced is still on disk.
  Future<_PendingVoiceRecording> _joinVoiceSegment(
    _PendingVoiceRecording continued,
    _PendingVoiceRecording segment,
  ) async {
    final extension = continued.path.split('.').last;
    final output = await _newVoiceRecordingPath(extension);
    final firstPath = continued.path;
    final secondPath = segment.path;
    final Duration duration;
    try {
      duration = await Isolate.run(
        () => mergeVoiceRecordings(
          firstPath: firstPath,
          secondPath: secondPath,
          outputPath: output,
        ),
      );
    } on Exception catch (error) {
      await Future.wait([
        _deleteFileIfExists(output),
        _deleteFileIfExists(segment.path),
      ]);
      if (mounted) {
        showErrorSnackBar(
          context,
          context.l10n.chatRoomContinueRecordingFailed,
          details: '$error',
          kind: ErrorVisibility.essential,
        );
      }
      return continued;
    }
    await voiceJoinGateForTesting;
    await Future.wait([
      _deleteFileIfExists(continued.path),
      _deleteFileIfExists(segment.path),
    ]);
    return _PendingVoiceRecording(
      path: output,
      fileName: output.split(Platform.pathSeparator).last,
      mimeType: continued.mimeType,
      duration: duration,
    );
  }

  void _clearPendingVoiceRecording() {
    final pending = _pendingVoiceRecording;
    if (pending == null) {
      return;
    }

    _deleteUnqueuedVoiceRecording(pending);
    setState(() => _pendingVoiceRecording = null);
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
    setState(() => _pendingVoiceRecording = null);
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

  void _disposeVoiceRecording() {
    _voiceLifecycle.dispose();
    _voiceSlide.dispose();
    for (final recording in [
      _pendingVoiceRecording,
      _continuedVoiceRecording,
    ]) {
      if (recording != null) {
        _deleteUnqueuedVoiceRecording(recording);
      }
    }
    // Cancelling removes the running segment once the recorder let go of it.
    if (_isRecordingVoice || _isStartingVoiceRecording) {
      unawaited(
        _audioRecorder
            .cancel()
            .catchError((Object _) {})
            .whenComplete(_audioRecorder.dispose),
      );
    } else {
      unawaited(_audioRecorder.dispose());
    }
  }

  Future<void> _deleteFileIfExists(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }
}
