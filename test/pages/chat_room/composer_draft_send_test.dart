import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';

const _roomId = '!drafts:localhost';
const _ownEventId = r'$mine';

/// Answers hub commands with an empty success and keeps drafts in memory per
/// slot. Each `send_message` and `edit_message` call fails once its entry in
/// [sendCalls] or [editCalls] is completed; draft loads wait for [loadGate].
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final List<Completer<void>> sendCalls = [];
  final List<Completer<void>> editCalls = [];
  Completer<void>? loadGate;
  int draftLoads = 0;
  final List<String> savedDrafts = [];
  final Map<String, Map<String, Object?>> drafts = {};

  Map<String, Object?>? draftIn(String slot) => drafts[slot];

  @override
  Stream<NativeEvent> get events => const Stream.empty();

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    if (name == 'send_message' || name == 'edit_message') {
      final call = Completer<void>();
      (name == 'send_message' ? sendCalls : editCalls).add(call);
      await call.future;
      return const NativeCommandResult(
        ok: false,
        error: 'Room timeline is unavailable',
        json: null,
        bytes: null,
      );
    }
    if (name == 'load_composer_draft') {
      draftLoads++;
      await loadGate?.future;
    }
    if (name == 'save_composer_draft') {
      final draft = (args['draft'] as Map).cast<String, Object?>();
      final slot = args['slot'] as String;
      savedDrafts.add('$slot ${draft['plainText']}');
      if ('${draft['plainText']}'.trim().isEmpty) {
        drafts.remove(slot);
      } else {
        drafts[slot] = draft;
      }
    }
    final json = switch (name) {
      'pinned_messages' => jsonEncode({
        'roomId': _roomId,
        'canPin': false,
        'isLoading': false,
        'messages': <Object>[],
      }),
      'load_composer_draft' => switch (drafts[args['slot']]) {
        final draft? => jsonEncode(draft),
        null => null,
      },
      'image_packs' => jsonEncode([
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
      ]),
      _ => null,
    };
    return NativeCommandResult(ok: true, error: null, json: json, bytes: null);
  }
}

class _FakeTimeline implements ChatTimelineSource {
  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => const Stream.empty();

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => [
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

  @override
  void dispose() {}
}

Future<void> _openRoom(
  WidgetTester tester,
  _FakeNative native, {
  bool settle = true,
}) async {
  MeteorNative.instanceForTesting = native;
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              _FakeTimeline(),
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
    await tester.pump(const Duration(seconds: 1));
    expect(native.draftIn('message')?['plainText'], 'first\nsecond');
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

  testWidgets('a failed edit takes over an idle composer as an edit', (
    tester,
  ) async {
    final native = _FakeNative();
    await _openRoom(tester, native);

    await _startEditingOwnMessage(tester);
    await tester.enterText(_composer, 'original, fixed');
    await tester.pump();
    await _submit(tester);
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
    await tester.pump(const Duration(seconds: 1));
    expect(native.draftIn('message')?['target'], {
      'kind': 'reply',
      'eventId': r'$event0',
    });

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
}
