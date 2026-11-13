import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor_files/meteor_files.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!attachments:localhost';
const _fileSelectorChannel = MethodChannel('plugins.flutter.io/file_selector');
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

/// Files whose copies the test sees being discarded.
class _RecordedCopies extends TransferredFiles {
  final List<Future<void>> discards = [];

  _RecordedCopies({super.paths, super.temporaryDirectory});

  @override
  Future<void> discardCopies() {
    final discard = super.discardCopies();
    discards.add(discard);
    return discard;
  }
}

class _FakeTransfer implements AttachmentTransfer {
  _FakeTransfer(this.answers, {this.mayHoldAttachment = false});

  final List<ClipboardAttachment> answers;
  final bool mayHoldAttachment;
  int reads = 0;

  /// Holds every read back until it completes, when set.
  Completer<void>? held;

  @override
  bool get supportsDrops => true;

  @override
  bool get supportsClipboard => true;

  @override
  Stream<AttachmentDragEvent> get drags => const Stream.empty();

  @override
  Future<ClipboardAttachment> readClipboard() async {
    final answer = answers[reads++];
    await held?.future;
    return answer;
  }

  @override
  Future<bool> clipboardMayHoldAttachment() async => mayHoldAttachment;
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
];

Future<void> _openRoom(
  WidgetTester tester, {
  Map<String, Object?> responses = const {},
  bool reducedMotion = false,
}) async {
  MeteorNative.instanceForTesting = FakeNative(
    responses: {...chatRoomResponses, ...responses},
  );
  tester.view.physicalSize = const Size(600, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final settings = createTestSettings();
  addTearDown(settings.dispose);
  await tester.pumpWidget(
    AppSettingsScope(
      controller: settings,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(disableAnimations: reducedMotion),
          child: child!,
        ),
        home: ChatRoomPage(
          roomId: _roomId,
          roomName: 'Room',
          timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
              FakeTimeline(messages: _timelineMessages()),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

final _composer = find.byType(TextField);

String _composerText(WidgetTester tester) =>
    tester.widget<TextField>(_composer).controller!.text;

Future<void> _paste(WidgetTester tester) async {
  await _pressPaste(tester);
  await tester.pumpAndSettle();
}

Future<void> _pressPaste(WidgetTester tester) async {
  await tester.tap(_composer);
  await tester.pump();
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

void main() {
  late int textPastes;
  late bool clipboardHasText;

  _FakeTransfer clipboard(
    List<ClipboardAttachment> answers, {
    bool mayHoldAttachment = false,
  }) {
    final transfer = _FakeTransfer(
      answers,
      mayHoldAttachment: mayHoldAttachment,
    );
    AttachmentTransfer.instanceForTesting = transfer;
    return transfer;
  }

  setUp(() {
    textPastes = 0;
    clipboardHasText = false;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        textPastes++;
        return {'text': 'caption that came along'};
      }
      if (call.method == 'Clipboard.hasStrings') {
        return {'value': clipboardHasText};
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    AttachmentTransfer.instanceForTesting = null;
    messenger
      ..setMockMethodCallHandler(SystemChannels.platform, null)
      ..setMockMethodCallHandler(_fileSelectorChannel, null)
      ..setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
  });

  testWidgets('a copied image that cannot be read is reported beside the '
      'composer instead of pasting its text', (tester) async {
    final transfer = clipboard([
      const ClipboardImageFailure(ClipboardImageError.undecodable),
      ClipboardImage(Uint8List.fromList([1, 2, 3]), 'image/png'),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(
      find.text('The copied image is damaged or in an unsupported format'),
      findsOne,
    );
    expect(_composerText(tester), isEmpty);
    expect(textPastes, 0);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 2);
    expect(
      find.text('The copied image is damaged or in an unsupported format'),
      findsNothing,
    );
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
  });

  group('the report beside the composer', () {
    const damaged = 'The copied image is damaged or in an unsupported format';

    double reportHeight(WidgetTester tester) => tester
        .getSize(
          find.ancestor(
            of: find.text(damaged),
            matching: find.byType(MotionReveal),
          ),
        )
        .height;

    /// Pastes the damaged image and lets the report come, without letting
    /// time pass.
    Future<void> pasteDamaged(WidgetTester tester) async {
      await _pressPaste(tester);
      for (
        var frame = 0;
        frame < 10 && find.text(damaged).evaluate().isEmpty;
        frame++
      ) {
        await tester.pump();
      }
      expect(find.text(damaged), findsOne);
    }

    testWidgets('opens over a short step and folds away a step sooner', (
      tester,
    ) async {
      clipboard([const ClipboardImageFailure(ClipboardImageError.undecodable)]);
      await _openRoom(tester);

      await pasteDamaged(tester);
      expect(reportHeight(tester), 0);
      await tester.pump(Durations.short4 ~/ 2);
      final opening = reportHeight(tester);
      expect(opening, greaterThan(0));
      await tester.pump(Durations.short4);
      final open = reportHeight(tester);
      expect(open, greaterThan(opening));

      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(Durations.short3 ~/ 2);
      expect(reportHeight(tester), inExclusiveRange(0, open));
      expect(find.text(damaged).hitTestable(), findsNothing);
      await tester.pump(Durations.short3);
      expect(find.text(damaged), findsNothing);
    });

    testWidgets('comes and goes at once under reduced motion', (tester) async {
      clipboard([const ClipboardImageFailure(ClipboardImageError.undecodable)]);
      await _openRoom(tester, reducedMotion: true);

      await pasteDamaged(tester);
      expect(reportHeight(tester), greaterThan(0));
      final open = reportHeight(tester);
      await tester.pumpAndSettle();
      expect(reportHeight(tester), open);

      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      expect(find.text(damaged), findsNothing);
    });
  });

  testWidgets('a copied web link pastes as text', (tester) async {
    final transfer = clipboard([
      const ClipboardFiles(
        TransferredFiles(uriList: 'https://example.org/page\n'),
      ),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(transfer.reads, 1);
    expect(textPastes, 1);
    expect(_composerText(tester), 'caption that came along');
    expect(find.widgetWithText(FilledButton, 'Send'), findsNothing);
  });

  testWidgets('a copied local file is previewed as an attachment', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('meteor_paste');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/notes.txt')
      ..writeAsStringSync('notes');
    final transfer = clipboard([
      ClipboardFiles(TransferredFiles(uriList: '${Uri.file(file.path)}\n')),
    ]);
    await _openRoom(tester);

    await _pressPaste(tester);
    // Inspecting the file is real I/O, which the fake clock never advances.
    while (find.text('notes.txt').evaluate().isEmpty && textPastes == 0) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(find.text('notes.txt'), findsOne);
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
  });

  testWidgets('copied files the portal could not hand over are reported as '
      'an attachment problem instead of pasting text', (tester) async {
    final transfer = clipboard([
      const ClipboardFiles(
        TransferredFiles(portalFailure: PortalFailure.failed),
      ),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(
      find.text(
        'The files could not be received through the desktop portal. '
        'Try again or pick them instead.',
      ),
      findsOne,
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('a picker that fails leaves a retry beside the composer, not a '
      'snack bar', (tester) async {
    var picks = 0;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_fileSelectorChannel, (call) async {
          picks++;
          if (picks == 1) {
            throw PlatformException(code: 'portal');
          }
          return null;
        });
    await _openRoom(tester);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();

    expect(find.text('The attachments could not be added'), findsOne);
    expect(find.byType(SnackBar), findsNothing);

    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();

    expect(picks, 2);
    expect(find.text('The attachments could not be added'), findsNothing);

    await tester.tap(find.byIcon(Icons.add));
    await tester.pumpAndSettle();
    await tester.tap(find.text('File'));
    await tester.pumpAndSettle();
    expect(picks, 3);
    expect(find.text('The attachments could not be added'), findsNothing);
  });

  testWidgets('copied files that could not be read are reported by why, '
      'not pasted as text', (tester) async {
    final transfer = clipboard([
      const ClipboardFiles(
        TransferredFiles(
          failures: [
            FileTransferFailure(
              'private.pdf',
              FileTransferError.permissionDenied,
            ),
            FileTransferFailure('gone.png', FileTransferError.missing),
          ],
        ),
      ),
    ]);
    await _openRoom(tester);

    await _paste(tester);

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(find.text('private.pdf'), findsOne);
    expect(find.text('No permission to read this file'), findsOne);
    expect(find.text('gone.png'), findsOne);
    expect(find.text('This file no longer exists'), findsOne);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('copies of pasted files are deleted once the preview is closed', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('meteor_pasted');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });
    final file = File('${directory.path}/report.txt')
      ..writeAsStringSync('report');
    final copies = _RecordedCopies(
      paths: [file.path],
      temporaryDirectory: directory.path,
    );
    clipboard([ClipboardFiles(copies)]);
    await _openRoom(tester);

    await _pressPaste(tester);
    while (find.text('report.txt').evaluate().isEmpty) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(copies.discards, isEmpty);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(copies.discards, isNotEmpty);
    while (directory.existsSync()) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    expect(textPastes, 0);
  });

  testWidgets('the selection menu offers to paste an attachment when the '
      'clipboard holds no text', (tester) async {
    final transfer = clipboard([
      ClipboardImage(Uint8List.fromList([1, 2, 3]), 'image/png'),
    ], mayHoldAttachment: true);
    await _openRoom(tester);

    await tester.longPress(_composer);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
  });

  testWidgets('the selection menu pastes text when the clipboard holds no '
      'attachment after all', (tester) async {
    clipboardHasText = true;
    final transfer = clipboard([const ClipboardText()]);
    await _openRoom(tester);

    await tester.longPress(_composer);
    await tester.pumpAndSettle();
    expect(find.text('Paste'), findsOne);
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 1);
    expect(_composerText(tester), 'caption that came along');
  });

  testWidgets('a paste the user declined to let Meteor read pastes '
      'nothing, not even the text that came along', (tester) async {
    clipboardHasText = true;
    final transfer = clipboard([const ClipboardDeclined()]);
    await _openRoom(tester);

    await tester.longPress(_composer);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 0);
    expect(_composerText(tester), isEmpty);
    expect(find.widgetWithText(FilledButton, 'Send'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets('the paste the selection menu adds pastes text when the '
      'clipboard holds text after all', (tester) async {
    final transfer = clipboard([
      const ClipboardText(),
    ], mayHoldAttachment: true);
    await _openRoom(tester);

    await tester.longPress(_composer);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste'));
    await tester.pumpAndSettle();

    expect(transfer.reads, 1);
    expect(textPastes, 1);
    expect(_composerText(tester), 'caption that came along');
  });

  testWidgets('copies of pasted files are deleted when the preview is '
      'closed after sending them failed', (tester) async {
    final directory = Directory.systemTemp.createTempSync('meteor_pasted');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });
    final file = File('${directory.path}/report.txt')
      ..writeAsStringSync('report');
    final copies = _RecordedCopies(
      paths: [file.path],
      temporaryDirectory: directory.path,
    );
    clipboard([ClipboardFiles(copies)]);
    await _openRoom(tester, responses: {'send_file': FakeNative.notFaked});

    await _pressPaste(tester);
    while (find.text('report.txt').evaluate().isEmpty) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Send'));
    await tester.pumpAndSettle();
    final native = MeteorNative.instance as FakeNative;
    expect(native.argsOf('send_file').single['isTemporary'], isTrue);
    expect(find.text('report.txt'), findsOne, reason: 'the preview stays');
    expect(copies.discards, isEmpty);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(copies.discards, isNotEmpty);
    while (directory.existsSync()) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
  });

  testWidgets('copies of files pasted into a room closed while they were '
      'read are deleted', (tester) async {
    final directory = Directory.systemTemp.createTempSync('meteor_pasted');
    addTearDown(() {
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    });
    final file = File('${directory.path}/report.txt')
      ..writeAsStringSync('report');
    final copies = _RecordedCopies(
      paths: [file.path],
      temporaryDirectory: directory.path,
    );
    final transfer = clipboard([ClipboardFiles(copies)])..held = Completer();
    await _openRoom(tester);

    await _pressPaste(tester);
    await tester.pump();
    expect(transfer.reads, 1);
    await tester.pumpWidget(const SizedBox());
    transfer.held!.complete();
    await tester.pump();

    expect(copies.discards, isNotEmpty);
    while (directory.existsSync()) {
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
    }
  });

  testWidgets('without an attachment or text on the clipboard the selection '
      'menu offers no paste', (tester) async {
    clipboard(const []);
    await _openRoom(tester);

    await tester.longPress(_composer);
    await tester.pumpAndSettle();

    expect(find.text('Paste'), findsNothing);
  });

  testWidgets('an image a keyboard inserts becomes an attachment', (
    tester,
  ) async {
    final transfer = clipboard(const []);
    await _openRoom(tester);
    await tester.tap(_composer);
    await tester.pump();

    final field = tester.widget<EditableText>(find.byType(EditableText));
    expect(
      field.contentInsertionConfiguration?.allowedMimeTypes,
      contains('image/gif'),
    );
    tester
        .state<EditableTextState>(find.byType(EditableText))
        .insertContent(
          KeyboardInsertedContent(
            mimeType: 'image/gif',
            uri: 'content://keyboard/1',
            data: Uint8List.fromList([1, 2, 3]),
          ),
        );
    await tester.pumpAndSettle();

    expect(transfer.reads, 0);
    expect(find.widgetWithText(FilledButton, 'Send'), findsOne);
    expect(find.textContaining('.gif'), findsOne);
  });
}
