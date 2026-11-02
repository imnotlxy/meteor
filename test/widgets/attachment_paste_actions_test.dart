import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/widgets/attachment_paste_actions.dart';

void main() {
  late TextEditingController controller;
  late int attachmentPastes;

  setUp(() {
    controller = TextEditingController(text: 'draft ');
    controller.selection = const TextSelection.collapsed(offset: 6);
    attachmentPastes = 0;
  });

  tearDown(() => controller.dispose());

  Future<void> pumpField(
    WidgetTester tester, {
    required bool clipboardHasAttachment,
  }) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.getData' => {'text': 'pasted text'},
        'Clipboard.hasStrings' => {'value': true},
        _ => null,
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AttachmentPasteActions(
            onPasteAttachments: () async {
              attachmentPastes++;
              return clipboardHasAttachment;
            },
            child: TextField(controller: controller, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  Future<void> pressPaste(WidgetTester tester) async {
    final control = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(control);
    await tester.pumpAndSettle();
  }

  testWidgets('an image on the clipboard is taken as an attachment', (
    tester,
  ) async {
    await pumpField(tester, clipboardHasAttachment: true);

    await pressPaste(tester);

    expect(attachmentPastes, 1);
    expect(controller.text, 'draft ');
  });

  testWidgets('plain text on the clipboard pastes into the field', (
    tester,
  ) async {
    await pumpField(tester, clipboardHasAttachment: false);

    await pressPaste(tester);

    expect(attachmentPastes, 1);
    expect(controller.text, 'draft pasted text');
  });

  testWidgets('without a handler the field pastes as usual', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AttachmentPasteActions(
            onPasteAttachments: null,
            child: TextField(controller: controller, autofocus: true),
          ),
        ),
      ),
    );
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => call.method == 'Clipboard.getData' ? {'text': 'x'} : null,
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pump();

    await pressPaste(tester);

    expect(controller.text, 'draft x');
  });

  testWidgets('typing still reaches the field after the handler goes away', (
    tester,
  ) async {
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    Widget field({required bool canPasteAttachments}) => MaterialApp(
      home: Scaffold(
        body: AttachmentPasteActions(
          onPasteAttachments: canPasteAttachments ? () async => false : null,
          child: TextField(controller: controller, focusNode: focusNode),
        ),
      ),
    );
    await tester.pumpWidget(field(canPasteAttachments: true));
    focusNode.requestFocus();
    await tester.pump();

    await tester.pumpWidget(field(canPasteAttachments: false));
    tester.testTextInput.enterText('typed');
    await tester.pump();

    expect(focusNode.hasFocus, isTrue);
    expect(controller.text, 'typed');
  });
}
