import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/composer/voice_recorder.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/message_document_reader.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor_files/meteor_files.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/immediate_disk.dart';

import 'package:meteor/shortcuts/send_message_shortcut.dart';
import 'package:record/record.dart';

const _roomId = '!drafts:localhost';
const _ownEventId = r'$mine';

/// Answers hub commands with an empty success and keeps drafts in memory per
/// slot. Each `send_message` and `edit_message` call fails once its entry in
/// [sendCalls] or [editCalls] is completed; draft loads wait for [loadGate].
/// Pastes are only wired up where attachment transfer is supported, so the
/// edit test pretends it is on every host.
class _SupportedTransfer implements AttachmentTransfer {
  @override
  bool get supportsDrops => true;

  @override
  bool get supportsClipboard => true;

  @override
  Stream<AttachmentDragEvent> get drags => const Stream.empty();

  @override
  Future<ClipboardAttachment> readClipboard() => throw UnimplementedError();

  @override
  Future<bool> clipboardMayHoldAttachment() async => false;
}

class _FakeNative extends FakeNative {
  _FakeNative()
    : super(
        responses: {
          ...chatRoomResponses,
          'room_members': {
            'members': [
              {
                'userId': '@carol:localhost',
                'displayName': 'Carol',
                'avatarUrl': null,
                'membership': 'joined',
                'role': 'user',
                'isCurrentUser': false,
                'powerLevel': 0,
                'canKick': false,
                'canBan': false,
                'canUnban': false,
                'canChangePowerLevel': false,
                'verification': 'unknown',
              },
            ],
            'canChangePowerLevels': false,
            'maxGrantablePowerLevel': 0,
            'defaultPowerLevel': 0,
            'canNotifyRoom': false,
          },
          'image_packs': [
            {
              'id': 'pack',
              'source': 'room',
              'displayName': 'Pack',
              'avatarUrl': null,
              'roomId': _roomId,
              'stateKey': '',
              'isEnabledGlobally': false,
              'images': [
                {
                  'shortcode': 'wave',
                  'url': 'mxc://localhost/wave',
                  'body': null,
                  'width': null,
                  'height': null,
                  'mimeType': null,
                  'size': null,
                  'isSticker': true,
                  'isEmoticon': false,
                },
              ],
            },
          ],
        },
      ) {
    responses['load_composer_draft'] = (Map<String, Object?> args) =>
        drafts[args['slot']];
  }

  final List<Completer<void>> sendCalls = [];
  final List<Completer<void>> editCalls = [];

  /// Fails `send_audio` the way a send that could not be queued does.
  bool failAudio = false;

  /// Holds `send_audio` back while the attachment is being queued.
  Completer<void>? audioGate;

  /// How many `room_members` requests fail before one succeeds.
  int memberFailures = 0;

  set loadGate(Completer<void> gate) => gates['load_composer_draft'] = gate;
  Completer<void>? get loadGate => gates['load_composer_draft'];

  final List<String> savedDrafts = [];
  final Map<String, Map<String, Object?>> drafts = {};

  Map<String, Object?>? draftIn(String slot) => drafts[slot];

  int get audioSends => argsOf('send_audio').length;
  int get draftLoads => argsOf('load_composer_draft').length;

  Map<String, Map<String, Object?>> get lastArgs => {
    for (final command in commands) command.name: command.args,
  };
  Map<String, Uint8List?> get lastPayloads => {
    for (final command in commands) command.name: command.payload,
  };

  @override
  Future<NativeCommandResult> onCommand(
    String name,
    Map<String, Object?> args,
    Uint8List? payload,
  ) async {
    switch (name) {
      case 'send_audio':
        await audioGate?.future;
        if (failAudio) {
          return const NativeCommandResult(
            ok: false,
            error: 'Room timeline is not available',
            json: null,
            bytes: null,
          );
        }
      case 'room_members' when memberFailures > 0:
        memberFailures--;
        return const NativeCommandResult(
          ok: false,
          error: 'Network error',
          json: null,
          bytes: null,
        );
      case 'send_message' || 'edit_message':
        final call = Completer<void>();
        (name == 'send_message' ? sendCalls : editCalls).add(call);
        await call.future;
        return const NativeCommandResult(
          ok: false,
          error: 'Room timeline is unavailable',
          json: null,
          bytes: null,
        );
      case 'save_composer_draft':
        final draft = (args['draft']! as Map).cast<String, Object?>();
        final slot = args['slot']! as String;
        savedDrafts.add('$slot ${draft['plainText']}');
        if ('${draft['plainText']}'.trim().isEmpty) {
          drafts.remove(slot);
        } else {
          drafts[slot] = draft;
        }
    }
    return super.onCommand(name, args, payload);
  }
}

List<ChatMessage> _timelineMessages() => [
  ChatMessage(
    id: 'id0',
    eventId: r'$event0',
    senderId: '@bob:localhost',
    senderName: 'bob',
    body: 'hello',
    timestamp: DateTime(2026, 10, 30),
  ),
  ChatMessage(
    id: 'id1',
    eventId: _ownEventId,
    senderId: '@me:localhost',
    senderName: 'me',
    body: 'original',
    timestamp: DateTime(2026, 10, 30, 1),
    isMe: true,
    canEdit: true,
  ),
];

Future<void> _openRoom(
  WidgetTester tester,
  _FakeNative native, {
  bool settle = true,
  String? threadRootEventId,
  TargetPlatform? platform,
  SendMessageShortcut? sendMessageShortcut,
}) async {
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final dataDir = Directory.systemTemp.createTempSync('meteor_drafts_test');
  addTearDown(() => dataDir.deleteSync(recursive: true));
  final settings = AppSettingsController(dataDir: dataDir.path);
  addTearDown(settings.dispose);
  if (sendMessageShortcut != null) {
    settings.setSendMessageShortcut(sendMessageShortcut).ignore();
  }
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        theme: platform == null ? null : ThemeData(platform: platform),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          threadRootEventId: threadRootEventId,
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: _timelineMessages()),
        ),
      ),
    ),
  );
  if (settle) {
    await tester.pumpAndSettle();
  } else {
    await tester.pump();
  }
}

Future<void> _leaveRoom(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump();
}

final _composer = find.byType(TextField);

String _composerText(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!.text;

Future<void> _startEditingOwnMessage(WidgetTester tester) async {
  await tester.longPress(find.textContaining('original').first);
  await tester.pumpAndSettle();
  await tester.tap(find.text('Edit'));
  await tester.pumpAndSettle();
}

Future<void> _submit(WidgetTester tester) async {
  final confirmEdit = find.byIcon(Icons.check_rounded);
  await tester.tap(
    confirmEdit.evaluate().isEmpty
        ? find.byIcon(Icons.arrow_upward_rounded)
        : confirmEdit,
  );
  await tester.pump();
}

/// The preview of what is edited or replied to closes over a short step.
Future<void> _letPreviewClose(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 200));
  await tester.pump();
}

void main() {
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('a message whose send fails comes back in front of the text '
      'typed meanwhile', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await tester.enterText(_composer, 'first');
    await tester.pump();
    await _submit(tester);
    await tester.enterText(_composer, 'second');
    await tester.pump(const Duration(seconds: 1));
    // The message being sent stays stored in front until it is queued.
    expect(native.savedDrafts.last, 'message first\nsecond');

    native.sendCalls.single.complete();
    await tester.pumpAndSettle();

    expect(_composerText(tester), 'first\nsecond');
    expect(find.textContaining('Failed to send message'), findsOneWidget);
    expect(find.byType(SnackBar), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(native.draftIn('message')?['plainText'], 'first\nsecond');
  });

  testWidgets('a message that could not be queued says so at the composer '
      'until its text changes or it is sent again', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);
    final failure = find.textContaining('Failed to send message');

    Future<void> failToSend() async {
      await _submit(tester);
      native.sendCalls.last.complete();
      await tester.pumpAndSettle();
    }

    await tester.enterText(_composer, 'first');
    await tester.pump();
    await failToSend();
    await tester.pump(const Duration(minutes: 1));
    expect(failure, findsOneWidget);

    /// Lets the failure fold away, which it does over a short step.
    Future<void> foldAway() async {
      await tester.pump(Durations.short3);
      await tester.pump(const Duration(milliseconds: 1));
    }

    await tester.enterText(_composer, 'first, corrected');
    await tester.pump();
    await foldAway();
    expect(failure, findsNothing);

    await failToSend();
    expect(failure, findsOneWidget);

    await _submit(tester);
    await foldAway();
    expect(failure, findsNothing);
    native.sendCalls.last.complete();
    await tester.pumpAndSettle();
    expect(failure, findsOneWidget);
  });

  testWidgets('the reason a message could not be queued opens over a short '
      'step and folds away a step sooner, as the reply strip does', (
    tester,
  ) async {
    final native = _FakeNative();
    await _openRoom(tester, native);
    final failure = find.textContaining('Failed to send message');
    double reasonHeight() => tester
        .getSize(
          find.ancestor(of: failure, matching: find.byType(MotionReveal)),
        )
        .height;

    await tester.enterText(_composer, 'first');
    await tester.pump();
    await _submit(tester);
    native.sendCalls.last.complete();
    for (var frame = 0; frame < 10 && failure.evaluate().isEmpty; frame++) {
      await tester.pump();
    }
    expect(reasonHeight(), 0);
    await tester.pump(Durations.short4 ~/ 2);
    final opening = reasonHeight();
    expect(opening, greaterThan(0));
    await tester.pump(Durations.short4);
    final open = reasonHeight();
    expect(open, greaterThan(opening));

    await tester.enterText(_composer, 'first, corrected');
    await tester.pump();
    await tester.pump(Durations.short3 ~/ 2);
    expect(reasonHeight(), inExclusiveRange(0, open));
    await tester.pump(Durations.short3);
    expect(failure, findsNothing);
  });

  testWidgets('/me sends the rest as an emote, also as a reply', (
    tester,
  ) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await tester.longPress(find.textContaining('hello').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    await tester.enterText(_composer, '/me waves');
    await tester.pump();
    await _submit(tester);

    final args = native.lastArgs['send_message'];
    expect(args?['body'], 'waves');
    expect(args?['isEmote'], isTrue);
    expect(args?['replyToEventId'], isNotNull);

    await tester.enterText(_composer, '/me');
    await tester.pump();
    await _submit(tester);
    expect(native.lastArgs['send_message']?['body'], '/me');
    expect(native.lastArgs['send_message']?['isEmote'], isFalse);

    for (final call in native.sendCalls) {
      call.complete();
    }
    await tester.pumpAndSettle();
  });

  testWidgets('starting and cancelling an edit brings the half-written '
      'message back', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await tester.enterText(_composer, 'half written');
    await tester.pump();
    await _startEditingOwnMessage(tester);

    expect(_composerText(tester), 'original');
    expect(find.text('Editing message'), findsOneWidget);
    expect(native.draftIn('message')?['plainText'], 'half written');
    expect(native.draftIn('edit')?['target'], {
      'kind': 'edit',
      'eventId': _ownEventId,
    });

    await tester.enterText(_composer, 'original, fixed');
    await tester.pump(const Duration(seconds: 1));
    expect(native.draftIn('edit')?['plainText'], 'original, fixed');
    expect(native.draftIn('message')?['plainText'], 'half written');

    await tester.tap(find.byTooltip('Cancel edit'));
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'half written');
    expect(find.text('Editing message'), findsNothing);
    expect(native.draftIn('edit'), isNull);
    expect(native.draftIn('message')?['plainText'], 'half written');
  });

  testWidgets('typing right after picking Edit in the message menu reaches '
      'the composer', (tester) async {
    AttachmentTransfer.instanceForTesting = _SupportedTransfer();
    addTearDown(() => AttachmentTransfer.instanceForTesting = null);
    final native = _FakeNative();
    await _openRoom(tester, native, platform: TargetPlatform.linux);

    await _startEditingOwnMessage(tester);
    // Unlike tester.enterText, this does not tap the field, which would
    // reconnect it to the text input on its own.
    tester.testTextInput.enterText('original, fixed');
    await tester.pump();

    expect(_composerText(tester), 'original, fixed');
  });

  testWidgets('a failed edit takes over an idle composer as an edit', (
    tester,
  ) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await _startEditingOwnMessage(tester);
    await tester.enterText(_composer, 'original, fixed');
    await tester.pump();
    await _submit(tester);
    await _letPreviewClose(tester);
    expect(_composerText(tester), isEmpty);
    expect(find.text('Editing message'), findsNothing);

    native.editCalls.single.complete();
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'original, fixed');
    expect(find.text('Editing message'), findsOneWidget);
    expect(native.draftIn('edit')?['plainText'], 'original, fixed');
    expect(native.draftIn('message'), isNull);
  });

  testWidgets('a failed edit waits behind a banner while another message is '
      'being written', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await _startEditingOwnMessage(tester);
    await tester.enterText(_composer, 'original, fixed');
    await tester.pump();
    await _submit(tester);
    await tester.enterText(_composer, 'new message');
    await tester.pump();

    native.editCalls.single.complete();
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'new message');
    expect(find.text('Editing message'), findsNothing);
    expect(find.textContaining('Continue editing'), findsOneWidget);
    expect(native.draftIn('edit')?['plainText'], 'original, fixed');
    expect(native.draftIn('message')?['plainText'], 'new message');

    await tester.tap(find.textContaining('Continue editing'));
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'original, fixed');
    expect(find.text('Editing message'), findsOneWidget);
    expect(find.textContaining('Continue editing'), findsNothing);
    expect(native.draftIn('message')?['plainText'], 'new message');

    await tester.tap(find.byTooltip('Cancel edit'));
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'new message');
    expect(native.draftIn('edit'), isNull);
  });

  testWidgets('a reopened room shows its uncommitted edit before the '
      'message', (tester) async {
    final native = _FakeNative()
      ..drafts['message'] = {
        'plainText': 'half written',
        'htmlText': null,
        'target': {'kind': 'reply', 'eventId': r'$event0'},
      }
      ..drafts['edit'] = {
        'plainText': 'original, fixed',
        'htmlText': null,
        'target': {'kind': 'edit', 'eventId': _ownEventId},
      };
    await _openRoom(tester, native);

    expect(_composerText(tester), 'original, fixed');
    expect(find.text('Editing message'), findsOneWidget);

    await tester.tap(find.byTooltip('Cancel edit'));
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'half written');
    expect(find.text('Replying to bob'), findsOneWidget);
    expect(native.draftIn('edit'), isNull);
  });

  testWidgets('a restored draft has its HTML read once, with the emoticons '
      'in it', (tester) async {
    final native = _FakeNative()
      ..drafts['message'] = {
        'plainText': 'so bold :party:',
        'htmlText':
            'so <strong>bold</strong> <img data-mx-emoticon '
            'src="mxc://localhost/party" alt=":party:" title=":party:" '
            'height="32" />',
        'target': null,
      };
    final reads = messageHtmlReads;
    await _openRoom(tester, native);

    expect(_composerText(tester), 'so bold :party:');
    expect(messageHtmlReads, reads + 1);

    // No pack of the room has the emoticon: it is known from the draft.
    await _submit(tester);
    final sent = native.lastArgs['send_message']?['formattedBody'];
    expect(sent, contains('<strong>bold</strong>'));
    expect(sent, contains('src="mxc://localhost/party"'));
    native.sendCalls.single.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('a restored draft the composer cannot edit as written keeps '
      'its emoticons', (tester) async {
    final native = _FakeNative()
      ..drafts['message'] = {
        'plainText': ':party: list',
        // A list is nothing the composer writes, so the plain text is
        // restored.
        'htmlText': '<img src="mxc://localhost/party" alt=":party:"><ul><li>list</li></ul>',
        'target': null,
      };
    final reads = messageHtmlReads;
    await _openRoom(tester, native);

    expect(_composerText(tester), ':party: list');
    expect(messageHtmlReads, reads + 1);

    await _submit(tester);
    expect(
      native.lastArgs['send_message']?['formattedBody'],
      contains('src="mxc://localhost/party"'),
    );
    native.sendCalls.single.complete();
    await tester.pumpAndSettle();
  });

  testWidgets('a message whose send fails while the reopened room is still '
      'loading is not lost', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);
    await tester.enterText(_composer, 'first');
    await tester.pump();
    await _submit(tester);
    await tester.enterText(_composer, 'second');
    await tester.pump(const Duration(seconds: 1));
    await _leaveRoom(tester);

    native.loadGate = Completer();
    final loadsBefore = native.draftLoads;
    // The controller is kept while its message is sending, so this page
    // shows it without loading again; the failure arrives here.
    await _openRoom(tester, native, settle: false);
    expect(native.draftLoads, loadsBefore);
    native.sendCalls.single.complete();
    await tester.pump();
    await _leaveRoom(tester);
    // Released once idle, so this page loads the drafts again, held back.
    await _openRoom(tester, native, settle: false);
    expect(native.draftLoads, loadsBefore + 1);
    native.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'first\nsecond');

    await tester.enterText(_composer, 'first\nsecond plus');
    await tester.pump();
    await _leaveRoom(tester);
    await tester.pumpAndSettle();
    expect(native.draftIn('message')?['plainText'], 'first\nsecond plus');
  });

  testWidgets('an edit cancelled before the drafts loaded stays cancelled', (
    tester,
  ) async {
    final native = _FakeNative()..loadGate = Completer();
    await _openRoom(tester, native, settle: false);
    await tester.pump(const Duration(milliseconds: 100));

    await _startEditingOwnMessage(tester);
    expect(find.text('Editing message'), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel edit'));
    await tester.pump();
    await _leaveRoom(tester);
    native.loadGate!.complete();
    await tester.pumpAndSettle();

    expect(native.draftIn('edit'), isNull);
  });

  testWidgets('an older edit failing late leaves the newer one waiting', (
    tester,
  ) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await _startEditingOwnMessage(tester);
    await tester.enterText(_composer, 'first try');
    await tester.pump();
    await _submit(tester);
    await _startEditingOwnMessage(tester);
    await tester.enterText(_composer, 'second try');
    await tester.pump();
    await _submit(tester);
    await tester.enterText(_composer, 'new message');
    await tester.pump();

    native.editCalls[1].complete();
    await tester.pumpAndSettle();
    native.editCalls[0].complete();
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'new message');

    await tester.tap(find.textContaining('Continue editing'));
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'second try');
    expect(native.draftIn('edit')?['plainText'], 'second try');
    expect(native.draftIn('message')?['plainText'], 'new message');
  });

  testWidgets('picking the same message to edit while the drafts load '
      'continues its stored edit', (tester) async {
    final native = _FakeNative()
      ..loadGate = Completer()
      ..drafts['edit'] = {
        'plainText': 'original, fixed',
        'htmlText': null,
        'target': {'kind': 'edit', 'eventId': _ownEventId},
      };
    await _openRoom(tester, native, settle: false);
    await tester.pump(const Duration(milliseconds: 100));

    await _startEditingOwnMessage(tester);
    expect(_composerText(tester), 'original');
    native.loadGate!.complete();
    await tester.pumpAndSettle();
    expect(_composerText(tester), 'original, fixed');
    expect(find.text('Editing message'), findsOneWidget);

    await _leaveRoom(tester);
    await tester.pumpAndSettle();
    expect(native.draftIn('edit')?['plainText'], 'original, fixed');
  });

  testWidgets('sending a sticker as a reply ends the reply in the stored '
      'draft too', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await tester.longPress(find.textContaining('hello').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();
    await tester.enterText(_composer, 'caption');

    await tester.tap(find.byTooltip('Stickers and emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(':wave:'));
    await tester.pumpAndSettle();
    expect(find.text('Replying to bob'), findsNothing);

    await _leaveRoom(tester);
    await tester.pumpAndSettle();
    expect(native.draftIn('message')?['plainText'], 'caption');
    expect(native.draftIn('message')?['target'], isNull);
  });

  testWidgets('a sticker sent in a thread goes to the thread', (tester) async {
    final native = _FakeNative();
    await _openRoom(tester, native, threadRootEventId: r'$event0');

    await tester.tap(find.byTooltip('Stickers and emoji'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(':wave:'));
    await tester.pumpAndSettle();

    expect(native.lastArgs['send_sticker']?['threadRootEventId'], r'$event0');
  });

  testWidgets('a voice message stays in the composer until it is queued, '
      'and after it could not be', (tester) async {
    final native = _FakeNative()..audioGate = Completer<void>();
    final recordings = _FakeRecorder(tester);
    await _openRoom(tester, native);

    await tester.longPress(find.textContaining('hello').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();

    await recordings.record();
    expect(find.byTooltip('Clear recording'), findsOneWidget);
    await _submit(tester);

    expect(native.lastArgs['send_audio']?['replyToEventId'], r'$event0');
    expect(native.lastArgs['send_audio']?['sourcePath'], recordings.path);
    expect(native.lastPayloads['send_audio'], isNull);
    expect(find.byTooltip('Clear recording'), findsOneWidget);
    expect(find.text('Replying to bob'), findsOneWidget);

    await _submit(tester);
    expect(native.audioSends, 1);

    native.failAudio = true;
    native.audioGate!.complete();
    await tester.pump();

    expect(find.text('Replying to bob'), findsOneWidget);
    expect(find.byTooltip('Clear recording'), findsOneWidget);
    expect(File(recordings.path!).existsSync(), isTrue);

    native
      ..failAudio = false
      ..audioGate = null;
    await _submit(tester);
    await _letPreviewClose(tester);

    expect(native.audioSends, 2);
    expect(find.text('Replying to bob'), findsNothing);
    expect(find.byTooltip('Clear recording'), findsNothing);
    expect(File(recordings.path!).existsSync(), isFalse);
  });

  testWidgets('a voice message recorded before picking a reply target can '
      'still be sent', (tester) async {
    final native = _FakeNative();
    final recordings = _FakeRecorder(tester);
    await _openRoom(tester, native);

    await recordings.record();
    await tester.longPress(find.textContaining('hello').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reply'));
    await tester.pumpAndSettle();

    final send = find.byTooltip('Send message');
    expect(
      tester
          .widget<IconButton>(
            find.ancestor(of: send, matching: find.byType(IconButton)),
          )
          .onPressed,
      isNotNull,
    );
    await tester.tap(send);
    await tester.pump();

    expect(native.audioSends, 1);
    expect(native.lastArgs['send_audio']?['replyToEventId'], r'$event0');
  });

  testWidgets('mentions load the room members again after a failed load', (
    tester,
  ) async {
    final native = _FakeNative()..memberFailures = 1;
    await _openRoom(tester, native);

    await tester.enterText(_composer, '@ca');
    await tester.pumpAndSettle();
    expect(find.text('Carol'), findsNothing);

    await tester.enterText(_composer, '@car');
    await tester.pumpAndSettle();
    expect(find.text('Carol'), findsOneWidget);
  });

  group('the send shortcut setting', () {
    Future<bool> pressEnter(
      WidgetTester tester,
      LogicalKeyboardKey? modifier,
    ) async {
      if (modifier != null) {
        await tester.sendKeyDownEvent(modifier);
      }
      final handled = await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (modifier != null) {
        await tester.sendKeyUpEvent(modifier);
      }
      await tester.pump();
      return handled;
    }

    Future<void> finish(WidgetTester tester, _FakeNative native) async {
      for (final call in [...native.sendCalls, ...native.editCalls]) {
        if (!call.isCompleted) {
          call.complete();
        }
      }
      await tester.pumpAndSettle();
    }

    for (final (shortcut, sendKeys, sendModifier, newLineModifier) in [
      (SendMessageShortcut.enter, 'Enter', null, LogicalKeyboardKey.shiftLeft),
      (
        SendMessageShortcut.primaryModifierEnter,
        'Ctrl+Enter',
        LogicalKeyboardKey.controlLeft,
        null,
      ),
    ]) {
      Future<void> expectEnterKeys(
        WidgetTester tester,
        List<Completer<void>> calls,
      ) async {
        expect(await pressEnter(tester, newLineModifier), isFalse);
        expect(calls, isEmpty);
        expect(await pressEnter(tester, sendModifier), isTrue);
        expect(calls, hasLength(1));
      }

      testWidgets('$sendKeys sends a reply', (tester) async {
        final native = _FakeNative();
        await _openRoom(
          tester,
          native,
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.longPress(find.textContaining('hello').first);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Reply'));
        await tester.pumpAndSettle();
        await tester.enterText(_composer, 'a reply');
        await tester.pump();

        await expectEnterKeys(tester, native.sendCalls);
        expect(native.lastArgs['send_message']?['body'], 'a reply');
        await finish(tester, native);
      });

      testWidgets('$sendKeys saves an edit', (tester) async {
        final native = _FakeNative();
        await _openRoom(
          tester,
          native,
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await _startEditingOwnMessage(tester);
        await tester.enterText(_composer, 'original, fixed');
        await tester.pump();

        await expectEnterKeys(tester, native.editCalls);
        expect(native.sendCalls, isEmpty);
        await finish(tester, native);
      });

      testWidgets('$sendKeys sends in a thread', (tester) async {
        final native = _FakeNative();
        await _openRoom(
          tester,
          native,
          threadRootEventId: r'$event0',
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.enterText(_composer, 'in the thread');
        await tester.pump();

        await expectEnterKeys(tester, native.sendCalls);
        expect(
          native.lastArgs['send_message']?['threadRootEventId'],
          r'$event0',
        );
        await finish(tester, native);
      });
    }
  });
}

/// Stands in for the microphone: holding the record button writes a small
/// file where the page asked for the recording.
///
/// What the page does with the recording on the disk is done at once, and
/// how long it plays is known without an isolate, so that each step the page
/// takes is over with the next pump. Real file work and an isolate end on
/// real time, which the fake clock neither drives nor waits for.
class _FakeRecorder extends RecordPlatform {
  _FakeRecorder(this.tester) {
    final previous = RecordPlatform.instance;
    RecordPlatform.instance = this;
    useImmediateDisk(_directory.path);
    measureVoiceRecordingForTesting = (_) async => const Duration(seconds: 1);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      _pathProviderChannel,
      (call) async => _directory.path,
    );
    addTearDown(() {
      RecordPlatform.instance = previous;
      measureVoiceRecordingForTesting = null;
      messenger.setMockMethodCallHandler(_pathProviderChannel, null);
      _directory.deleteSync(recursive: true);
    });
  }

  static const _pathProviderChannel = MethodChannel(
    'plugins.flutter.io/path_provider',
  );

  /// Past the shortest recording that counts, on the page's own stopwatch.
  static const _talking = Duration(milliseconds: 400);

  final WidgetTester tester;
  final Directory _directory = Directory.systemTemp.createTempSync('voice');
  String? path;

  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async =>
      true;

  @override
  Future<bool> isEncoderSupported(
    String recorderId,
    AudioEncoder encoder,
  ) async => true;

  @override
  Future<void> start(
    String recorderId,
    RecordConfig config, {
    required String path,
  }) async {
    this.path = path;
    File(path).writeAsBytesSync([1, 2, 3]);
  }

  @override
  Future<String?> stop(String recorderId) async => path;

  @override
  Future<void> dispose(String recorderId) async {}

  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);

  /// Holds the record button long enough to keep the recording.
  Future<void> record() async {
    final gesture = await tester.startGesture(
      tester.getCenter(find.byIcon(Icons.mic_none_rounded)),
    );
    await tester.pump();
    expect(path, isNotNull, reason: 'the recorder runs');
    await tester.runAsync(() => Future<void>.delayed(_talking));
    await gesture.up();
    await tester.pump();
  }
}
