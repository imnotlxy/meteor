import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio_platform_interface/just_audio_platform_interface.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';
import 'package:meteor/services/playback_problem.dart';

import '../../support/fake_timeline.dart';

const _roomId = '!room:localhost';

Widget _app(Widget child, {double width = 360}) => MaterialApp(
  locale: const Locale('en'),
  localizationsDelegates: appLocalizationsDelegates,
  supportedLocales: appSupportedLocales,
  home: Scaffold(
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

ChatMessage _voice(String id) => ChatMessage(
  id: id,
  senderId: '@me:localhost',
  senderName: 'Me',
  body: '',
  audioSource: 'mxc://localhost/$id',
  audioMimeType: 'audio/ogg',
  audioDurationMillis: 4000,
  audioSize: 12000,
  audioFileName: '$id.ogg',
  timestamp: DateTime(2026),
);

/// Keeps the room links opened instead of following them.
class _RecordingLinkHandler implements MatrixLinkHandler {
  final opened = <MatrixRoomLink>[];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) {}
}

/// A voice message someone else sent, unless [isMe].
ChatMessage _receivedVoice(
  String id, {
  bool isMe = false,
  bool isRetracted = false,
}) => ChatMessage(
  id: id,
  eventId: '\$$id',
  senderId: isMe ? '@me:localhost' : '@alice:localhost',
  senderName: isMe ? 'Me' : 'Alice',
  body: '',
  audioSource: 'mxc://localhost/$id',
  audioMimeType: 'audio/ogg',
  audioDurationMillis: 4000,
  audioSize: 12000,
  audioFileName: '$id.ogg',
  isVoiceMessage: true,
  isMe: isMe,
  redaction: isRetracted ? const ChatRedaction() : null,
  timestamp: DateTime(2026),
);

/// Serves every voice message's file from a path named after its source,
/// as Rust's media cache would.
class _MediaCacheNative extends MeteorNative {
  _MediaCacheNative() : super.forTesting();

  /// Names each answer after how many files were asked for so far, to tell
  /// a path asked for again from one remembered.
  bool numbersAnswers = false;
  var _answers = 0;

  /// The path of each lease handed out and not released yet.
  final held = <int, String>{};
  var _leases = 0;

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'message_media_file_release') {
      held.remove(args['lease']);
      return const NativeCommandResult(
        ok: true,
        error: null,
        json: null,
        bytes: null,
      );
    }
    final source = args['mediaSource'] as String?;
    final suffix = numbersAnswers ? '-${++_answers}' : '';
    final lease = ++_leases;
    final path = source == null
        ? null
        : '/cache/${Uri.parse(source).pathSegments.last}$suffix.ogg';
    if (path != null) {
      held[lease] = path;
    }
    return NativeCommandResult(
      ok: name == 'message_media_file',
      error: null,
      json: path == null ? null : jsonEncode({'path': path, 'lease': lease}),
      bytes: null,
    );
  }
}

class _FakeAudioPlatform extends JustAudioPlatform {
  final players = <_FakeAudioPlayer>[];
  final unplayable = <String>{};

  @override
  Future<AudioPlayerPlatform> init(InitRequest request) async {
    final player = _FakeAudioPlayer(request.id, this);
    players.add(player);
    return player;
  }

  @override
  Future<DisposePlayerResponse> disposePlayer(
    DisposePlayerRequest request,
  ) async => DisposePlayerResponse();

  @override
  Future<DisposeAllPlayersResponse> disposeAllPlayers(
    DisposeAllPlayersRequest request,
  ) async => DisposeAllPlayersResponse();
}

class _FakeAudioPlayer extends AudioPlayerPlatform {
  static const length = Duration(seconds: 4);

  final _FakeAudioPlatform platform;
  final _events = StreamController<PlaybackEventMessage>.broadcast();
  String? loadedUri;
  Duration position = Duration.zero;

  _FakeAudioPlayer(super.id, this.platform);

  void _emit(ProcessingStateMessage state) {
    _events.add(
      PlaybackEventMessage(
        processingState: state,
        updateTime: DateTime.now(),
        updatePosition: position,
        bufferedPosition: length,
        duration: length,
        icyMetadata: null,
        currentIndex: 0,
        androidAudioSessionId: null,
      ),
    );
  }

  /// Reports [elapsed] more of playback, as the platform does while playing.
  void advance(Duration elapsed) {
    position += elapsed;
    _emit(ProcessingStateMessage.ready);
  }

  void finish() {
    position = length;
    _emit(ProcessingStateMessage.completed);
  }

  @override
  Stream<PlaybackEventMessage> get playbackEventMessageStream => _events.stream;

  @override
  Future<LoadResponse> load(LoadRequest request) async {
    final message = request.audioSourceMessage;
    final source =
        (message is ConcatenatingAudioSourceMessage
                ? message.children.single
                : message)
            as UriAudioSourceMessage;
    loadedUri = source.uri;
    if (platform.unplayable.contains(Uri.parse(source.uri).path)) {
      throw PlatformException(code: 'abort', message: 'cannot play');
    }
    position = Duration.zero;
    _emit(ProcessingStateMessage.ready);
    return LoadResponse(duration: length);
  }

  @override
  Future<PlayResponse> play(PlayRequest request) async => PlayResponse();

  @override
  Future<PauseResponse> pause(PauseRequest request) async => PauseResponse();

  @override
  Future<SeekResponse> seek(SeekRequest request) async {
    position = request.position ?? Duration.zero;
    _emit(ProcessingStateMessage.ready);
    return SeekResponse();
  }

  @override
  Future<SetVolumeResponse> setVolume(SetVolumeRequest request) async =>
      SetVolumeResponse();

  @override
  Future<SetSpeedResponse> setSpeed(SetSpeedRequest request) async =>
      SetSpeedResponse();

  @override
  Future<SetLoopModeResponse> setLoopMode(SetLoopModeRequest request) async =>
      SetLoopModeResponse();

  @override
  Future<SetShuffleModeResponse> setShuffleMode(
    SetShuffleModeRequest request,
  ) async => SetShuffleModeResponse();

  @override
  Future<SetShuffleOrderResponse> setShuffleOrder(
    SetShuffleOrderRequest request,
  ) async => SetShuffleOrderResponse();

  @override
  Future<DisposeResponse> dispose(DisposeRequest request) async {
    await _events.close();
    return DisposeResponse();
  }
}

void main() {
  late _FakeAudioPlatform audio;

  setUpAll(() {
    audio = _FakeAudioPlatform();
    JustAudioPlatform.instance = audio;
    // just_audio asks audio_session for its configuration under test.
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('com.ryanheise.audio_session'),
          (_) async => null,
        );
  });

  late _MediaCacheNative native;

  setUp(() async {
    native = _MediaCacheNative();
    MeteorNative.instanceForTesting = native;
    audio.unplayable.clear();
    await resetVoicePlaybackForTesting();
  });

  tearDown(() async {
    await resetVoicePlaybackForTesting();
    MeteorNative.instanceForTesting = null;
  });

  _FakeAudioPlayer activePlayer() => audio.players.last;

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  group('download button', () {
    testWidgets('a video message can always be saved', (tester) async {
      await tester.pumpWidget(
        _app(
          videoMessageContentForTesting(
            roomId: _roomId,
            message: ChatMessage(
              id: r'$video',
              senderId: '@me:localhost',
              senderName: 'Me',
              body: '',
              fileSource: 'mxc://localhost/clip',
              fileName: 'clip.mp4',
              fileMimeType: 'video/mp4',
              fileSize: 2048,
              video: const ChatMessageVideo(
                duration: Duration(seconds: 12),
                width: 1280,
                height: 720,
              ),
              timestamp: DateTime(2026),
            ),
          ),
        ),
      );

      expect(find.byTooltip('Download clip.mp4'), findsOneWidget);
      expect(find.bySemanticsLabel('Play video clip.mp4'), findsOneWidget);
      expect(find.text('0:12'), findsOneWidget);
    });

    testWidgets('a video still uploading offers nothing to play or save', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          videoMessageContentForTesting(
            roomId: _roomId,
            message: ChatMessage(
              id: 'pending-upload-1',
              senderId: '@me:localhost',
              senderName: 'Me',
              body: '',
              fileName: 'clip.mp4',
              fileMimeType: 'video/mp4',
              fileSize: 64 << 20,
              sendState: ChatMessageSendState.sending,
              transactionId: '1',
              video: const ChatMessageVideo(
                duration: Duration(seconds: 12),
                width: 1280,
                height: 720,
              ),
              timestamp: DateTime(2026),
            ),
          ),
        ),
      );

      expect(tester.takeException(), isNull);
      expect(find.byTooltip('Download clip.mp4'), findsNothing);
      expect(find.bySemanticsLabel('Play video clip.mp4'), findsNothing);
      expect(find.text('0:12'), findsOneWidget);
    });

    testWidgets('a voice message can always be saved', (tester) async {
      await tester.pumpWidget(
        _app(
          audioMessageContentForTesting(roomId: _roomId, message: _voice('a')),
        ),
      );

      expect(find.byTooltip('Download a.ogg'), findsOneWidget);
    });
  });

  group('voice playback', () {
    // Position updates keep timers running until the player stops.
    Future<void> stopPlayback(WidgetTester tester) async {
      await tester.runAsync(resetVoicePlaybackForTesting);
      await settle(tester);
      await tester.pumpWidget(const SizedBox());
      // Outlasts the timeout each file request arms.
      await tester.pump(const Duration(minutes: 2));
    }

    testWidgets('plays, pauses, seeks and goes back to the start when it '
        'finishes', (tester) async {
      await tester.pumpWidget(
        _app(
          audioMessageContentForTesting(roomId: _roomId, message: _voice('a')),
        ),
      );

      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      final player = activePlayer();
      expect(Uri.parse(player.loadedUri!).path, '/cache/a.ogg');
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.pause_rounded));
      await settle(tester);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

      final waveform = tester.getRect(
        find.byWidgetPredicate(
          (widget) => widget.runtimeType.toString() == '_AudioProgressSlider',
        ),
      );
      await tester.tapAt(
        Offset(waveform.left + waveform.width * 0.625, waveform.center.dy),
      );
      await settle(tester);
      expect(player.position.inMilliseconds, closeTo(2500, 50));

      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      player.finish();
      await settle(tester);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(player.position, Duration.zero);
      await stopPlayback(tester);
    });

    testWidgets('starting one voice message stops the other', (tester) async {
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('a'),
              ),
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('b'),
              ),
            ],
          ),
        ),
      );

      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/b.ogg');
      final pauseIcon = tester.getCenter(find.byIcon(Icons.pause_rounded));
      final secondPlayer = tester.getCenter(find.byTooltip('Download b.ogg'));
      expect((pauseIcon.dy - secondPlayer.dy).abs(), lessThan(40));
      await stopPlayback(tester);
    });

    testWidgets('while one voice message plays, only its own player follows '
        'the position', (tester) async {
      const ids = ['a', 'b', 'c', 'd', 'e', 'f'];
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              for (final id in ids)
                audioMessageContentForTesting(
                  roomId: _roomId,
                  message: _voice(id),
                ),
            ],
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      final rebuildsById = <String, int>{};
      final previousCallback = debugOnRebuildDirtyWidget;
      debugOnRebuildDirtyWidget = (element, builtOnce) {
        // The player's own rebuilds, not those of animations inside it.
        final widget = element.widget;
        final type = widget.runtimeType.toString();
        Widget? player;
        if (type == '_MessageAudioPlayer') {
          player = widget;
        } else if (type.startsWith('ValueListenableBuilder<_AudioPlayback')) {
          element.visitAncestorElements((ancestor) {
            player = ancestor.widget;
            return false;
          });
        }
        if (player != null) {
          final id = ((player as dynamic).message as ChatMessage).id;
          rebuildsById[id] = (rebuildsById[id] ?? 0) + 1;
        }
      };
      try {
        for (var frame = 0; frame < 60; frame++) {
          activePlayer().advance(const Duration(milliseconds: 16));
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          await tester.pump(const Duration(milliseconds: 16));
        }
      } finally {
        debugOnRebuildDirtyWidget = previousCallback;
      }

      expect(rebuildsById['a'], greaterThan(0));
      expect(rebuildsById.keys, ['a']);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsNWidgets(5));
      await stopPlayback(tester);
    });

    testWidgets('a voice message fetched earlier is asked for again when '
        'played, as the cache may have let it go', (tester) async {
      native.numbersAnswers = true;
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('a'),
              ),
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('b'),
              ),
            ],
          ),
        ),
      );

      // Fetching the file and leasing it to the player are two requests.
      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/a-2.ogg');
      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/b-4.ogg');

      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/a-5.ogg');
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
      await stopPlayback(tester);
    });

    testWidgets('the cache keeps the copy a voice message plays from until '
        'another one plays', (tester) async {
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('a'),
              ),
              audioMessageContentForTesting(
                roomId: _roomId,
                message: _voice('b'),
              ),
            ],
          ),
        ),
      );

      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(native.held.values, ['/cache/a.ogg']);

      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      expect(native.held.values, ['/cache/b.ogg']);

      await stopPlayback(tester);
      expect(native.held, isEmpty);
    });

    testWidgets('a finished voice message goes on to the next one in the '
        'chat that was not heard yet', (tester) async {
      final messages = [
        _receivedVoice('a'),
        _receivedVoice('b', isMe: true),
        _receivedVoice('c'),
        _receivedVoice('d'),
      ];
      final chat = offerVoiceQueueForTesting(
        roomId: _roomId,
        roomName: 'Garden',
        timeline: FakeTimeline(messages: messages),
      );
      addTearDown(chat.close);
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              for (final message in messages)
                audioMessageContentForTesting(
                  roomId: _roomId,
                  message: message,
                ),
            ],
          ),
        ),
      );

      // Heard before, so playing in sequence passes it by.
      await tester.tap(find.byIcon(Icons.play_arrow_rounded).at(3));
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/d.ogg');

      await tester.tap(find.byIcon(Icons.play_arrow_rounded).first);
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/a.ogg');

      activePlayer().finish();
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/c.ogg');
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      activePlayer().finish();
      await settle(tester);
      expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/c.ogg');
      expect(find.byIcon(Icons.pause_rounded), findsNothing);
      await stopPlayback(tester);
    });

    testWidgets('a voice message plays on after its chat closes, under a bar '
        'that controls it', (tester) async {
      final message = _receivedVoice('a');
      final chat = offerVoiceQueueForTesting(
        roomId: _roomId,
        roomName: 'Garden',
        timeline: FakeTimeline(messages: [message]),
      );
      await tester.pumpWidget(
        _app(
          Column(
            children: [
              const VoicePlaybackBar(shownRoomId: _roomId),
              audioMessageContentForTesting(roomId: _roomId, message: message),
            ],
          ),
        ),
      );
      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);
      expect(find.text('Alice'), findsNothing);

      chat.close();
      await tester.pumpWidget(_app(const VoicePlaybackBar()));
      await settle(tester);
      expect(find.text('Alice'), findsOneWidget);
      expect(find.textContaining('Garden'), findsOneWidget);
      expect(native.held.values, ['/cache/a.ogg']);

      await tester.tap(find.byTooltip('Pause'));
      await settle(tester);
      expect(find.byTooltip('Play'), findsOneWidget);

      await tester.tap(find.byTooltip('Close player'));
      await settle(tester);
      expect(find.text('Alice'), findsNothing);
      expect(native.held, isEmpty);
      await stopPlayback(tester);
    });

    group('after its chat closed', () {
      const thread = r'$root';

      String playing() => Uri.parse(activePlayer().loadedUri!).path;

      /// Plays the first of [timeline]'s messages from a chat that stays
      /// open until the test closes it.
      Future<VoiceQueueOfferForTesting> playFirst(
        WidgetTester tester,
        FakeTimeline timeline, {
        String? threadRootEventId,
      }) async {
        final chat = offerVoiceQueueForTesting(
          roomId: _roomId,
          roomName: 'Garden',
          timeline: timeline,
          threadRootEventId: threadRootEventId,
        );
        await tester.pumpWidget(
          _app(
            audioMessageContentForTesting(
              roomId: _roomId,
              message: timeline.messages.first,
            ),
          ),
        );
        await tester.tap(find.byIcon(Icons.play_arrow_rounded));
        await settle(tester);
        return chat;
      }

      testWidgets('a voice message retracted meanwhile is not played', (
        tester,
      ) async {
        final timeline = FakeTimeline(
          messages: [
            _receivedVoice('a'),
            _receivedVoice('b'),
            _receivedVoice('c'),
          ],
        );
        final chat = await playFirst(tester, timeline);
        chat.close();
        expect(timeline.isDisposed, isFalse);

        timeline.messages = [
          _receivedVoice('a'),
          _receivedVoice('b', isRetracted: true),
          _receivedVoice('c'),
        ];
        activePlayer().finish();
        await settle(tester);

        expect(playing(), '/cache/c.ogg');
        await stopPlayback(tester);
        expect(timeline.isDisposed, isTrue);
      });

      testWidgets('a message that arrived meanwhile is played', (tester) async {
        final timeline = FakeTimeline(messages: [_receivedVoice('a')]);
        final chat = await playFirst(tester, timeline);
        chat.close();

        timeline.messages = [_receivedVoice('a'), _receivedVoice('b')];
        activePlayer().finish();
        await settle(tester);

        expect(playing(), '/cache/b.ogg');
        await stopPlayback(tester);
      });

      testWidgets('nothing stays held once the last message ended', (
        tester,
      ) async {
        final timeline = FakeTimeline(messages: [_receivedVoice('a')]);
        final chat = await playFirst(tester, timeline);
        chat.close();
        expect(native.held.values, ['/cache/a.ogg']);

        activePlayer().finish();
        await settle(tester);

        expect(native.held, isEmpty);
        expect(timeline.isDisposed, isTrue);
        await stopPlayback(tester);
      });

      testWidgets('closing a chat whose message already ended holds nothing', (
        tester,
      ) async {
        final timeline = FakeTimeline(messages: [_receivedVoice('a')]);
        final chat = await playFirst(tester, timeline);
        activePlayer().finish();
        await settle(tester);
        expect(native.held.values, ['/cache/a.ogg']);

        chat.close();
        await settle(tester);

        expect(native.held, isEmpty);
        expect(timeline.isDisposed, isTrue);
        await stopPlayback(tester);
      });

      testWidgets('a file that cannot be played lets go of the timeline', (
        tester,
      ) async {
        final timeline = FakeTimeline(
          messages: [_receivedVoice('a'), _receivedVoice('b')],
        );
        final chat = await playFirst(tester, timeline);
        chat.close();

        audio.unplayable.add('/cache/b.ogg');
        activePlayer().finish();
        await settle(tester);

        expect(native.held, isEmpty);
        expect(timeline.isDisposed, isTrue);
        await stopPlayback(tester);
      });

      testWidgets('playback goes on from the old timeline until the reopened '
          'chat has loaded the playing message', (tester) async {
        final old = FakeTimeline(
          messages: [
            _receivedVoice('a'),
            _receivedVoice('b'),
            _receivedVoice('c'),
          ],
        );
        (await playFirst(tester, old)).close();

        var loaded = <ChatMessage>[];
        final reopened = offerVoiceQueueForTesting(
          roomId: _roomId,
          roomName: 'Garden',
          timeline: FakeTimeline(),
          messages: () => loaded,
        );
        addTearDown(reopened.close);
        reopened.messagesChanged();
        expect(old.isDisposed, isFalse);

        activePlayer().finish();
        await settle(tester);
        expect(playing(), '/cache/b.ogg');

        // The newest page only: it does not reach the playing message.
        loaded = [_receivedVoice('c')];
        reopened.messagesChanged();
        expect(old.isDisposed, isFalse);

        loaded = old.messages;
        reopened.messagesChanged();
        expect(old.isDisposed, isTrue);

        activePlayer().finish();
        await settle(tester);
        expect(playing(), '/cache/c.ogg');
        await stopPlayback(tester);
      });

      testWidgets('another chat opening leaves the timeline kept', (
        tester,
      ) async {
        final kept = FakeTimeline(
          messages: [_receivedVoice('a'), _receivedVoice('b')],
        );
        (await playFirst(tester, kept, threadRootEventId: thread)).close();

        final mainChat = offerVoiceQueueForTesting(
          roomId: _roomId,
          roomName: 'Garden',
          timeline: FakeTimeline(messages: kept.messages),
        );
        addTearDown(mainChat.close);
        mainChat.messagesChanged();

        expect(kept.isDisposed, isFalse);
        await stopPlayback(tester);
      });

      testWidgets('a thread closing brings up the bar in its room', (
        tester,
      ) async {
        final timeline = FakeTimeline(messages: [_receivedVoice('a')]);
        final chat = await playFirst(
          tester,
          timeline,
          threadRootEventId: thread,
        );

        await tester.pumpWidget(
          _app(
            const VoicePlaybackBar(
              shownRoomId: _roomId,
              shownThreadRootEventIds: {null, thread},
            ),
          ),
        );
        await settle(tester);
        expect(find.byTooltip('Close player'), findsNothing);

        chat.close();
        await tester.pumpWidget(
          _app(const VoicePlaybackBar(shownRoomId: _roomId)),
        );
        await settle(tester);
        expect(find.byTooltip('Close player'), findsOneWidget);

        await tester.tap(find.byTooltip('Close player'));
        await settle(tester);
        expect(native.held, isEmpty);
        expect(timeline.isDisposed, isTrue);
        await stopPlayback(tester);
      });

      testWidgets('the main timeline playing shows in a thread page on top', (
        tester,
      ) async {
        final chat = await playFirst(
          tester,
          FakeTimeline(messages: [_receivedVoice('a')]),
        );
        addTearDown(chat.close);

        await tester.pumpWidget(
          _app(
            const VoicePlaybackBar(
              shownRoomId: _roomId,
              shownThreadRootEventIds: {thread},
            ),
          ),
        );
        await settle(tester);

        expect(find.byTooltip('Close player'), findsOneWidget);
        await stopPlayback(tester);
      });
    });

    group('the bar\'s player', () {
      late _RecordingLinkHandler links;

      setUp(() {
        links = _RecordingLinkHandler();
        MatrixLinkRouter.instance.attach(links);
      });

      tearDown(() => MatrixLinkRouter.instance.detach(links));

      Future<VoiceQueueOfferForTesting> playOutsideItsChat(
        WidgetTester tester, {
        List<ChatMessage>? messages,
        double width = 360,
      }) async {
        final queue = messages ?? [_receivedVoice('a')];
        final chat = offerVoiceQueueForTesting(
          roomId: _roomId,
          roomName: 'Garden',
          timeline: FakeTimeline(messages: queue),
        );
        await tester.pumpWidget(
          _app(
            audioMessageContentForTesting(
              roomId: _roomId,
              message: queue.first,
            ),
          ),
        );
        await tester.tap(find.byIcon(Icons.play_arrow_rounded));
        await settle(tester);
        chat.close();
        await tester.pumpWidget(_app(const VoicePlaybackBar(), width: width));
        await settle(tester);
        return chat;
      }

      Finder slider() => find.byKey(VoicePlaybackBar.sliderKey);

      testWidgets('shows the waveform and the time, as the bubble does', (
        tester,
      ) async {
        await playOutsideItsChat(tester);

        expect(slider(), findsOneWidget);
        activePlayer().advance(const Duration(seconds: 1));
        await settle(tester);
        expect(find.text('0:01 / 0:04'), findsOneWidget);
        await stopPlayback(tester);
      });

      testWidgets('dragging the waveform seeks without opening the message', (
        tester,
      ) async {
        await playOutsideItsChat(tester);

        final rect = tester.getRect(slider());
        final drag = await tester.startGesture(rect.centerLeft);
        await drag.moveBy(const Offset(40, 0));
        await drag.moveTo(rect.center);
        await tester.pump();
        expect(activePlayer().position, Duration.zero);
        await drag.up();
        await settle(tester);

        expect(activePlayer().position.inMilliseconds, closeTo(2000, 20));
        expect(find.text('0:02 / 0:04'), findsOneWidget);
        expect(links.opened, isEmpty);
        await stopPlayback(tester);
      });

      testWidgets('tapping the waveform seeks without opening the message', (
        tester,
      ) async {
        await playOutsideItsChat(tester);

        final rect = tester.getRect(slider());
        await tester.tapAt(rect.centerLeft + Offset(rect.width * 0.75, 0));
        await settle(tester);

        expect(activePlayer().position.inMilliseconds, closeTo(3000, 20));
        expect(links.opened, isEmpty);
        await stopPlayback(tester);
      });

      testWidgets('tapping who sent it opens the message and keeps playing', (
        tester,
      ) async {
        await playOutsideItsChat(tester);

        await tester.tap(find.text('Alice'));
        await settle(tester);

        expect(links.opened.single.roomIdOrAlias, _roomId);
        expect(links.opened.single.eventId, r'$a');
        expect(find.byTooltip('Pause'), findsOneWidget);
        await stopPlayback(tester);
      });

      testWidgets('a drag across the next track starting does not seek it', (
        tester,
      ) async {
        await playOutsideItsChat(
          tester,
          messages: [_receivedVoice('a'), _receivedVoice('b')],
        );

        final rect = tester.getRect(slider());
        final drag = await tester.startGesture(rect.centerLeft);
        await drag.moveBy(const Offset(40, 0));
        await drag.moveTo(rect.center);
        await tester.pump();

        activePlayer().finish();
        await settle(tester);
        expect(Uri.parse(activePlayer().loadedUri!).path, '/cache/b.ogg');

        await drag.up();
        await settle(tester);
        expect(activePlayer().position, Duration.zero);
        await stopPlayback(tester);
      });

      for (final width in const [280.0, 360.0, 559.0, 560.0, 1200.0]) {
        testWidgets('fits in $width logical pixels, even at a large text '
            'size with long names', (tester) async {
          tester.view.physicalSize = const Size(1400, 900);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);

          final longName = 'A very long name ' * 8;
          final message = ChatMessage(
            id: 'a',
            eventId: r'$a',
            senderId: '@alice:localhost',
            senderName: longName,
            body: '',
            audioSource: 'mxc://localhost/a',
            audioMimeType: 'audio/ogg',
            audioDurationMillis: 4000,
            audioSize: 12000,
            audioFileName: 'a.ogg',
            isVoiceMessage: true,
            timestamp: DateTime(2026),
          );
          await playOutsideItsChat(tester, messages: [message], width: width);
          await tester.pumpWidget(
            _app(
              const MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(1.6)),
                child: VoicePlaybackBar(),
              ),
              width: width,
            ),
          );
          await settle(tester);

          expect(tester.takeException(), isNull);
          expect(slider(), findsOneWidget);
          await stopPlayback(tester);
        });
      }
    });

    testWidgets('a voice message without its decoder explains what to '
        'install and still offers the download', (tester) async {
      await tester.runAsync(
        () => resetVoicePlaybackForTesting(
          resolveProblem: (_) => const MissingCodecs(['Opus decoder']),
        ),
      );
      audio.unplayable.add('/cache/a.ogg');
      await tester.pumpWidget(
        _app(
          audioMessageContentForTesting(roomId: _roomId, message: _voice('a')),
        ),
      );

      await tester.tap(find.byIcon(Icons.play_arrow_rounded));
      await settle(tester);

      expect(find.textContaining('Opus decoder'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline_rounded), findsOneWidget);
      expect(find.byTooltip('Download a.ogg'), findsOneWidget);
      await stopPlayback(tester);
    });
  });
}
