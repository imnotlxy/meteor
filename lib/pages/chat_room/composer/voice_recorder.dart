import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/audio/message_audio.dart';
import 'package:meteor/pages/chat_room/composer/compose_bar.dart';
import 'package:meteor/services/attachments/voice_recording_merge.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/formatting_text_field.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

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

/// How a recording is to end, in rising order of precedence: asked for
/// several times while it stops, the strongest wish wins.
enum _VoiceRecordingEnd { keep, send, discard }

/// Holds up a join that has finished, for tests to act in that moment.
@visibleForTesting
Future<void>? voiceJoinGateForTesting;

/// Measures a recording in place of the isolate that reads its file, for
/// widget tests: their fake clock cannot wait for an isolate's answer.
@visibleForTesting
Future<Duration> Function(String path)? measureVoiceRecordingForTesting;

/// Runs the work on recordings that goes to an isolate in place of
/// [Isolate.run], for tests to wait for its answer, which their fake clock
/// does not.
@visibleForTesting
Future<R> Function<R>(FutureOr<R> Function() work)? runVoiceIsolateForTesting;

/// Makes the clock that tells a press from something said, for tests to run
/// it on their fake clock.
@visibleForTesting
Stopwatch Function()? voiceStopwatchForTesting;

/// What a [VoiceRecorder] needs from the composer it records for.
abstract interface class VoiceRecorderHost {
  FormattingTextEditingController get textController;
  FocusNode get inputFocusNode;
  ChatMessage? get replyingToMessage;
  ChatMessage? get editingMessage;
  void returnToLive();
  void endReplyAfterSending(String? replyToEventId);
}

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
class VoiceRecorder extends ChangeNotifier {
  VoiceRecorder(
    this._host, {
    required this.context,
    required this.roomId,
    required this.threadRootEventId,
  }) {
    _voiceLifecycle = AppLifecycleListener(
      onHide: _pauseVoiceRecordingOnPhones,
    );
  }

  final VoiceRecorderHost _host;
  final BuildContext context;
  final String roomId;
  final String? threadRootEventId;

  FormattingTextEditingController get _textController => _host.textController;
  FocusNode get _inputFocusNode => _host.inputFocusNode;
  ChatMessage? get _replyingToMessage => _host.replyingToMessage;
  ChatMessage? get _editingMessage => _host.editingMessage;
  void _returnToLive() => _host.returnToLive();
  void _endReplyAfterSending(String? replyToEventId) =>
      _host.endReplyAfterSending(replyToEventId);

  void _update(VoidCallback change) {
    final wasRecording = isRecording;
    final hadPending = _pendingVoiceRecording;
    change();
    if (isRecording != wasRecording ||
        !identical(_pendingVoiceRecording, hadPending)) {
      _contentSwaps++;
    }
    notifyListeners();
  }

  /// How often the composer swapped the text field, the recording and the
  /// pending recording. Each one it shows fades out on its own, even when the
  /// same kind comes back before the last has gone, so each needs a key of
  /// its own.
  int _contentSwaps = 0;

  /// Below this a press was a tap rather than something said.
  static const _shortestVoiceSegment = Duration(milliseconds: 300);

  final AudioRecorder _audioRecorder = AudioRecorder();

  VoiceRecordingStage _voiceRecordingStage = VoiceRecordingStage.idle;
  VoiceRecordingStage get stage => _voiceRecordingStage;
  bool get isRecording => _voiceRecordingStage != VoiceRecordingStage.idle;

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
  PendingVoiceRecording? _continuedVoiceRecording;
  PendingVoiceRecording? _pendingVoiceRecording;
  PendingVoiceRecording? get pending => _pendingVoiceRecording;

  /// The recording stays in the composer until the send queue has stored it,
  /// so a recording that could not be queued is still there to send again.
  /// Its file belongs to the send until then.
  PendingVoiceRecording? _queueingVoiceRecording;

  VoiceComposer get composer => VoiceComposer(
    contentSwap: _contentSwaps,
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
    if (isRecording ||
        _isStartingVoiceRecording ||
        _editingMessage != null ||
        _textController.text.trim().isNotEmpty ||
        _pendingVoiceRecording != null) {
      return;
    }
    await _startVoiceSegment(
      stage: locked ? VoiceRecordingStage.locked : VoiceRecordingStage.holding,
    );
  }

  Future<void> _resumeVoiceRecording() async {
    final pending = _pendingVoiceRecording;
    if (pending == null ||
        _isStartingVoiceRecording ||
        identical(pending, _queueingVoiceRecording)) {
      return;
    }
    final playback = MessageAudioPlaybackController.instance;
    if (playback.snapshot.value.activeKey ==
        pendingVoicePlaybackKey(pending.path)) {
      playback.stop();
    }
    await _startVoiceSegment(
      stage: VoiceRecordingStage.locked,
      continuing: pending,
    );
  }

  Future<void> _startVoiceSegment({
    required VoiceRecordingStage stage,
    PendingVoiceRecording? continuing,
  }) async {
    _isStartingVoiceRecording = true;
    _lockOnceVoiceRecordingStarted = false;
    _voiceRecordingEnd = null;
    if (continuing != null) {
      _update(() {
        _voiceRecordingStage = stage;
        _continuedVoiceRecording = continuing;
        _pendingVoiceRecording = null;
      });
    }

    var isRunning = false;
    try {
      final hasPermission = await _audioRecorder.hasPermission();
      if (!context.mounted) {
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
        if (!context.mounted) {
          return;
        }
      }
    } catch (error) {
      if (!context.mounted) {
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

  Future<bool> _startVoiceRecorder(VoiceRecordingStage stage) async {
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
    if (!context.mounted) {
      await _audioRecorder.stop();
      unawaited(_deleteFileIfExists(path));
      return false;
    }

    _update(() {
      _voiceRecordingStage = stage;
      _voiceRecordingPath = path;
      _voiceRecordingStopwatch =
          (voiceStopwatchForTesting?.call() ?? Stopwatch())..start();
    });
    return true;
  }

  Future<String> _newVoiceRecordingPath(String extension) async {
    final tempDir = await getTemporaryDirectory();
    await tempDir.create(recursive: true);
    final timestamp = DateTime.now().microsecondsSinceEpoch;
    return '${tempDir.path}${Platform.pathSeparator}voice-$timestamp.$extension';
  }

  void _lockVoiceRecording() {
    if (_isStartingVoiceRecording) {
      _lockOnceVoiceRecordingStarted = true;
      return;
    }
    if (_voiceRecordingStage != VoiceRecordingStage.holding) {
      return;
    }
    _voiceSlide.value = Offset.zero;
    _update(() => _voiceRecordingStage = VoiceRecordingStage.locked);
  }

  Future<_VoiceRecordingFormat> _preferredVoiceRecordingFormat() async {
    final appleRecorder =
        defaultTargetPlatform == TargetPlatform.iOS ||
        defaultTargetPlatform == TargetPlatform.macOS;
    if (!appleRecorder) {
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

  Future<void> finishAndSend() =>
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
    if (!isRecording) {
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
    if (!context.mounted) {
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
    if (!context.mounted) {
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
      if (!context.mounted) {
        return;
      }
      await _concludeVoiceRecording(continued);
      return;
    }

    final finished = continued == null
        ? PendingVoiceRecording(
            path: path,
            fileName: path.split(Platform.pathSeparator).last,
            mimeType: _voiceRecordingMimeType(path),
            duration: await _recordedDuration(path, clocked: duration),
          )
        : await _joinVoiceSegment(continued, path);
    if (!context.mounted) {
      unawaited(_deleteFileIfExists(finished.path));
      return;
    }
    await _concludeVoiceRecording(finished);
  }

  /// Does what the user wants by now with [finished], everything that is left
  /// of the recording.
  Future<void> _concludeVoiceRecording(PendingVoiceRecording? finished) async {
    final end = _voiceRecordingEnd;
    _voiceRecordingEnd = null;
    if (end == _VoiceRecordingEnd.discard) {
      if (finished != null) {
        _deleteUnqueuedVoiceRecording(finished);
      }
      // A press never had the keyboard up, and must not bring it up now.
      final wasLocked = _voiceRecordingStage == VoiceRecordingStage.locked;
      _showFinishedVoiceRecording(null);
      if (wasLocked) {
        _inputFocusNode.requestFocus();
      }
      return;
    }
    _showFinishedVoiceRecording(finished);
    if (end == _VoiceRecordingEnd.send) {
      await sendPending();
    }
  }

  /// Leaves the recording stage for the composer showing [pending], in one
  /// step so that the text field does not flash up in between.
  void _showFinishedVoiceRecording(PendingVoiceRecording? pending) {
    _voiceSlide.value = Offset.zero;
    _update(() {
      _voiceRecordingStage = VoiceRecordingStage.idle;
      _voiceRecordingPath = null;
      _voiceRecordingStopwatch = null;
      _continuedVoiceRecording = null;
      _pendingVoiceRecording = pending;
    });
  }

  /// How long the file at [path] plays, which is what a message has to say of
  /// it. The time [clocked] while recording is not that: the microphone is
  /// open before the clock starts, by as long as the recorder takes to come
  /// up, and what reaches the file after the clock stops is the recorder's
  /// matter too. It only stands in for a container that cannot be read.
  Future<Duration> _recordedDuration(
    String path, {
    required Duration clocked,
  }) async {
    try {
      if (measureVoiceRecordingForTesting case final measure?) {
        return await measure(path);
      }
      return await _inIsolate(() => measureVoiceRecording(path));
    } on Exception {
      return clocked;
    }
  }

  Future<R> _inIsolate<R>(FutureOr<R> Function() work) =>
      (runVoiceIsolateForTesting ?? Isolate.run)(work);

  /// Keeps what was there before when the segment cannot be joined on, which
  /// takes the recording changing format under way, such as a headset with
  /// another sample rate.
  /// Returns once the files it replaced are gone, so that the composer never
  /// shows a recording while what it replaced is still on disk.
  Future<PendingVoiceRecording> _joinVoiceSegment(
    PendingVoiceRecording continued,
    String secondPath,
  ) async {
    final extension = continued.path.split('.').last;
    final output = await _newVoiceRecordingPath(extension);
    final firstPath = continued.path;
    final Duration duration;
    try {
      duration = await _inIsolate(
        () => mergeVoiceRecordings(
          firstPath: firstPath,
          secondPath: secondPath,
          outputPath: output,
        ),
      );
    } on Exception catch (error) {
      await Future.wait([
        _deleteFileIfExists(output),
        _deleteFileIfExists(secondPath),
      ]);
      if (context.mounted) {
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
      _deleteFileIfExists(secondPath),
    ]);
    return PendingVoiceRecording(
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
    _update(() => _pendingVoiceRecording = null);
    _inputFocusNode.requestFocus();
  }

  void _deleteUnqueuedVoiceRecording(PendingVoiceRecording recording) {
    if (!identical(recording, _queueingVoiceRecording)) {
      unawaited(_deleteFileIfExists(recording.path));
    }
  }

  Future<void> sendPending() async {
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
        roomId: roomId,
        threadRootEventId: threadRootEventId,
        fileName: pending.fileName,
        mimeType: pending.mimeType,
        sourcePath: pending.path,
        durationMillis: pending.duration.inMilliseconds,
        replyToEventId: replyToEventId,
      );
    } on HubException catch (error) {
      if (context.mounted) {
        showHubErrorSnackBar(context, failureMessage, error);
      }
      return;
    } finally {
      _queueingVoiceRecording = null;
    }
    unawaited(_deleteFileIfExists(pending.path));
    if (!context.mounted || !identical(_pendingVoiceRecording, pending)) {
      return;
    }
    _update(() => _pendingVoiceRecording = null);
    _endReplyAfterSending(replyToEventId);
    _inputFocusNode.requestFocus();
  }

  void discardPending() {
    final pendingVoiceRecording = _pendingVoiceRecording;
    if (pendingVoiceRecording != null) {
      _deleteUnqueuedVoiceRecording(pendingVoiceRecording);
      _contentSwaps++;
    }
    _pendingVoiceRecording = null;
  }

  @override
  void dispose() {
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
    if (isRecording || _isStartingVoiceRecording) {
      unawaited(
        _audioRecorder
            .cancel()
            .catchError((Object _) {})
            .whenComplete(_audioRecorder.dispose),
      );
    } else {
      unawaited(_audioRecorder.dispose());
    }
    super.dispose();
  }

  Future<void> _deleteFileIfExists(String path) async {
    try {
      await File(path).delete();
    } catch (_) {}
  }
}
