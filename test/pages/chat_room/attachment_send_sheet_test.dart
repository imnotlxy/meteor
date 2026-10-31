import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/attachments/pending_attachment.dart';
import 'package:meteor/services/cancellation.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/shortcuts/send_message_shortcut.dart';

typedef _Sent = ({String name, String? caption, bool isSpoiler});

typedef _ImageEditor = Future<PendingAttachment?> Function(
  PendingAttachment attachment, {
  required bool Function() isStillWanted,
});

PendingAttachment _file(String name, {int size = 10}) => PendingAttachment(
  name: name,
  mimeType: 'application/pdf',
  data: AttachmentFile(path: '/tmp/$name', size: size),
);

PendingAttachment _image(String name) => PendingAttachment(
  name: name,
  mimeType: 'image/png',
  data: AttachmentBytes(Uint8List.fromList([1, 2, 3])),
);

void main() {
  late List<_Sent> sent;
  late Set<String> failing;
  late TextEditingController composer;

  setUp(() {
    sent = [];
    failing = {};
    composer = TextEditingController(text: 'half-written message');
  });

  tearDown(() => composer.dispose());

  Future<void> send(
    PendingAttachment attachment, {
    required String? caption,
    required bool isSpoiler,
    required Cancellation cancellation,
  }) async {
    if (failing.contains(attachment.name)) {
      throw HubException('upload limit', code: HubErrorCode.tooLarge);
    }
    sent.add((name: attachment.name, caption: caption, isSpoiler: isSpoiler));
  }

  final navigatorKey = GlobalKey<NavigatorState>();

  Future<void> openSheet(
    WidgetTester tester,
    List<PendingAttachment> attachments, {
    _ImageEditor? onEditImage,
    Future<void> Function(
      PendingAttachment attachment, {
      required String? caption,
      required bool isSpoiler,
      required Cancellation cancellation,
    })?
    onSend,
    TargetPlatform? platform,
    SendMessageShortcut? sendMessageShortcut,
  }) async {
    final dataDir = Directory.systemTemp.createTempSync('meteor_caption_test');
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
          navigatorKey: navigatorKey,
          localizationsDelegates: appLocalizationsDelegates,
          home: Scaffold(
            body: Builder(
              builder: (context) => Column(
                children: [
                  TextField(controller: composer),
                  TextButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (context) => Dialog(
                        child: attachmentSendSheetForTesting(
                          attachments: attachments,
                          onSend: onSend ?? send,
                          onEditImage: onEditImage,
                        ),
                      ),
                    ),
                    child: const Text('open'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('sends every attachment with the caption on the last one', (
    tester,
  ) async {
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);
    expect(find.text('Send 2 attachments'), findsOne);

    await tester.enterText(
      find.widgetWithText(TextField, 'Add a caption'),
      '  Both reports  ',
    );
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, [
      (name: 'a.pdf', caption: null, isSpoiler: false),
      (name: 'b.pdf', caption: 'Both reports', isSpoiler: false),
    ]);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('a removed attachment is not sent', (tester) async {
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);

    await tester.tap(find.byTooltip('Remove a.pdf'));
    await tester.pumpAndSettle();
    expect(find.text('Send attachment'), findsOne);
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['b.pdf']);
  });

  testWidgets('cancelling sends nothing and keeps the composer draft', (
    tester,
  ) async {
    await openSheet(tester, [_image('shot.png')]);
    await tester.enterText(
      find.widgetWithText(TextField, 'Add a caption'),
      'caption',
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(sent, isEmpty);
    expect(find.byType(Dialog), findsNothing);
    expect(composer.text, 'half-written message');
  });

  testWidgets('cancelling while an attachment is prepared gives up on it '
      'and sends nothing more', (tester) async {
    final preparing = <String, Cancellation>{};
    await openSheet(
      tester,
      [_file('clip.webm'), _file('b.pdf')],
      onSend:
          (
            attachment, {
            required caption,
            required isSpoiler,
            required cancellation,
          }) async {
            preparing[attachment.name] = cancellation;
            // Like a still frame that never comes, until given up on.
            await cancellation.whenCancelled;
          },
    );

    await tester.tap(find.text('Send'));
    await tester.pump();
    expect(preparing.keys, ['clip.webm']);
    expect(preparing['clip.webm']!.isCancelled, isFalse);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(preparing['clip.webm']!.isCancelled, isTrue);
    expect(preparing.keys, ['clip.webm'], reason: 'b.pdf is not sent');
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('a preview that goes away gives up on what it prepares', (
    tester,
  ) async {
    Cancellation? preparing;
    await openSheet(
      tester,
      [_file('clip.webm')],
      onSend:
          (
            attachment, {
            required caption,
            required isSpoiler,
            required cancellation,
          }) {
            preparing = cancellation;
            return cancellation.whenCancelled;
          },
    );
    await tester.tap(find.text('Send'));
    await tester.pump();

    await tester.pumpWidget(const SizedBox());

    expect(preparing?.isCancelled, isTrue);
  });

  testWidgets('images can be sent as spoilers, files never are', (
    tester,
  ) async {
    await openSheet(tester, [_image('shot.png'), _file('a.pdf')]);

    await tester.tap(find.text('Mark as spoiler'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent, [
      (name: 'shot.png', caption: null, isSpoiler: true),
      (name: 'a.pdf', caption: null, isSpoiler: false),
    ]);
  });

  testWidgets(
    'an attachment that cannot be read blocks sending until removed',
    (tester) async {
      await openSheet(tester, [
        _file('a.pdf'),
        PendingAttachment.unusable('host.txt', AttachmentProblem.notShared),
      ]);

      expect(
        find.text(
          'Meteor was not given access to this file. Drop it from a file '
          'manager or pick it again.',
        ),
        findsOne,
      );
      expect(
        find.text('Remove the attachments that cannot be sent to continue'),
        findsOne,
      );
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent, isEmpty);

      await tester.tap(find.byTooltip('Remove host.txt'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent.map((s) => s.name), ['a.pdf']);
    },
  );

  testWidgets('a failed send stays in the preview to retry', (tester) async {
    failing.add('b.pdf');
    await openSheet(tester, [_file('a.pdf'), _file('b.pdf')]);

    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['a.pdf']);
    expect(find.text('Send attachment'), findsOne);
    expect(find.textContaining('Could not send file'), findsOne);
    expect(find.text('Retry'), findsOne);

    failing.clear();
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();

    expect(sent.map((s) => s.name), ['a.pdf', 'b.pdf']);
    expect(find.byType(Dialog), findsNothing);
  });

  group('editing an image', () {
    // Created inside each test, so it completes in the test's fake async zone.
    late Completer<PendingAttachment?> editorResult;
    late List<bool Function()> editRequests;

    Future<PendingAttachment?> edit(
      PendingAttachment attachment, {
      required bool Function() isStillWanted,
    }) {
      editRequests.add(isStillWanted);
      return editorResult.future;
    }

    bool isEnabled(WidgetTester tester, Finder button) {
      final widget = tester.widget<ButtonStyleButton>(button);
      return widget.onPressed != null;
    }

    VoidCallback? iconAction(WidgetTester tester, IconData icon) => tester
        .widget<IconButton>(find.widgetWithIcon(IconButton, icon))
        .onPressed;

    void startEditing() {
      editorResult = Completer();
      editRequests = [];
    }

    testWidgets('locks the preview until the editor returns', (tester) async {
      startEditing();
      await openSheet(tester, [_image('shot.png')], onEditImage: edit);

      await tester.tap(find.byTooltip('Edit image'));
      await tester.pump();

      expect(editRequests, hasLength(1));
      expect(
        isEnabled(tester, find.widgetWithText(TextButton, 'Cancel')),
        isFalse,
      );
      expect(
        isEnabled(tester, find.widgetWithText(FilledButton, 'Send')),
        isFalse,
      );
      expect(iconAction(tester, Icons.edit_outlined), isNull);
      expect(iconAction(tester, Icons.close), isNull);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      expect(find.byType(Dialog), findsOne);
      expect(editRequests.single(), isTrue);

      editorResult.complete(
        PendingAttachment(
          name: 'shot_edited.png',
          mimeType: 'image/png',
          data: AttachmentBytes(Uint8List.fromList([4, 5, 6])),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('shot_edited.png'), findsOne);
      expect(
        isEnabled(tester, find.widgetWithText(FilledButton, 'Send')),
        isTrue,
      );
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(sent.map((s) => s.name), ['shot_edited.png']);
    });

    testWidgets('a preview that went away no longer wants its editor', (
      tester,
    ) async {
      startEditing();
      await openSheet(tester, [_image('shot.png')], onEditImage: edit);
      await tester.tap(find.byTooltip('Edit image'));
      await tester.pump();
      expect(editRequests.single(), isTrue);

      await tester.pumpWidget(const SizedBox());

      expect(editRequests.single(), isFalse);
      editorResult.complete(null);
    });

    testWidgets('a finished send closes only the preview', (tester) async {
      final sending = Completer<void>();
      await openSheet(
        tester,
        [_image('shot.png')],
        onSend: (
          attachment, {
          required caption,
          required isSpoiler,
          required cancellation,
        }) => sending.future,
      );

      await tester.tap(find.text('Send'));
      await tester.pump();
      unawaited(
        navigatorKey.currentState!.push(
          MaterialPageRoute<void>(builder: (_) => const Text('above')),
        ),
      );
      await tester.pumpAndSettle();

      sending.complete();
      await tester.pumpAndSettle();

      expect(find.text('above'), findsOne);
      expect(find.byType(Dialog, skipOffstage: false), findsNothing);
    });
  });

  group('the caption', () {
    final caption = find.widgetWithText(TextField, 'Add a caption');

    Future<bool> pressEnter(
      WidgetTester tester, [
      LogicalKeyboardKey? modifier,
    ]) async {
      if (modifier != null) {
        await tester.sendKeyDownEvent(modifier);
      }
      final handled = await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (modifier != null) {
        await tester.sendKeyUpEvent(modifier);
      }
      await tester.pumpAndSettle();
      return handled;
    }

    testWidgets('spans lines on desktop and sends from the keyboard on '
        'phones', (tester) async {
      await openSheet(tester, [_file('a.pdf')], platform: TargetPlatform.linux);
      var field = tester.widget<TextField>(caption);
      expect(field.keyboardType, TextInputType.multiline);
      expect(field.textInputAction, TextInputAction.newline);

      await tester.pumpWidget(const SizedBox());
      await openSheet(tester, [
        _file('a.pdf'),
      ], platform: TargetPlatform.android);
      field = tester.widget<TextField>(caption);
      expect(field.textInputAction, TextInputAction.send);
    });

    testWidgets('a held send key that cannot send adds no line breaks', (
      tester,
    ) async {
      await openSheet(tester, [
        _file('a.pdf'),
        PendingAttachment.unusable('host.txt', AttachmentProblem.notShared),
      ], platform: TargetPlatform.linux);
      await tester.enterText(caption, 'Report');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      expect(await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(sent, isEmpty);
      expect(tester.widget<TextField>(caption).controller?.text, 'Report');
    });

    for (final (shortcut, sendModifier, newLineModifier) in [
      (SendMessageShortcut.enter, null, LogicalKeyboardKey.shiftLeft),
      (
        SendMessageShortcut.primaryModifierEnter,
        LogicalKeyboardKey.controlLeft,
        null,
      ),
    ]) {
      testWidgets('follows the send shortcut (${shortcut.name})', (
        tester,
      ) async {
        await openSheet(
          tester,
          [_file('a.pdf')],
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.enterText(caption, 'Report');

        expect(await pressEnter(tester, newLineModifier), isFalse);
        expect(sent, isEmpty);
        expect(await pressEnter(tester, sendModifier), isTrue);
        expect(sent, [(name: 'a.pdf', caption: 'Report', isSpoiler: false)]);
      });

      testWidgets('waits for the IME to commit (${shortcut.name})', (
        tester,
      ) async {
        await openSheet(
          tester,
          [_file('a.pdf')],
          platform: TargetPlatform.linux,
          sendMessageShortcut: shortcut,
        );
        await tester.showKeyboard(caption);
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'baogao',
            selection: TextSelection.collapsed(offset: 6),
            composing: TextRange(start: 0, end: 6),
          ),
        );
        await tester.pump();

        expect(await pressEnter(tester, sendModifier), isFalse);
        expect(sent, isEmpty);
        expect(find.byType(Dialog), findsOne);
      });
    }
  });
}
