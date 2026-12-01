import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';
import '../../support/message_documents.dart';

const _roomId = '!room:localhost';

ChatMessage _message(
  String eventId,
  String body,
  ChatTextKind textKind, {
  String? formattedBody,
}) => ChatMessage(
  id: eventId,
  eventId: eventId,
  senderId: '@bob:localhost',
  senderName: 'Bob <3',
  body: body,
  formattedBody: formattedBody,
  content: TextContent(textKind),
  timestamp: DateTime(2026, 11, 3),
);

/// The effective style of the run that starts with [text], in the paragraph
/// containing it.
TextStyle? _styleOf(WidgetTester tester, String text) {
  final paragraph = tester.widget<RichText>(
    find.byWidgetPredicate(
      (widget) =>
          widget is RichText && widget.text.toPlainText().contains(text),
    ),
  );
  TextStyle? search(InlineSpan span, TextStyle? inherited) {
    final style = inherited?.merge(span.style) ?? span.style;
    if (span is! TextSpan) return null;
    if (span.text?.startsWith(text) ?? false) return style;
    for (final child in span.children ?? const <InlineSpan>[]) {
      final found = search(child, style);
      if (found != null) return found;
    }
    return null;
  }

  return search(paragraph.text, null);
}

void main() {
  readHtmlWithoutDocuments();
  setUp(
    () => MeteorNative.instanceForTesting = FakeNative(
      responses: chatRoomResponses,
    ),
  );
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<ColorScheme> pumpMessages(
    WidgetTester tester,
    List<ChatMessage> messages,
  ) async {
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
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(messages: messages),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return Theme.of(tester.element(find.byType(ChatRoomPage))).colorScheme;
  }

  testWidgets('an emote reads as an action of its sender, upright', (
    tester,
  ) async {
    await pumpMessages(tester, [
      _message(r'$plain', 'waves', ChatTextKind.emote),
      _message(
        r'$html',
        'jumps high',
        ChatTextKind.emote,
        formattedBody: 'jumps <strong>high</strong>',
      ),
      _message(
        r'$emphasis',
        'is really happy',
        ChatTextKind.emote,
        formattedBody: 'is <em>really</em> happy',
      ),
    ]);

    expect(find.textContaining('* Bob <3 waves', findRichText: true), findsOne);
    expect(
      _styleOf(tester, '* Bob <3 waves')?.fontStyle,
      isNot(FontStyle.italic),
    );
    expect(
      find.textContaining('* Bob <3 jumps high', findRichText: true),
      findsOne,
    );
    expect(
      _styleOf(tester, '* Bob <3 jumps')?.fontStyle,
      isNot(FontStyle.italic),
    );
    // What the sender emphasised stays emphasised.
    expect(
      _styleOf(tester, '* Bob <3 is ')?.fontStyle,
      isNot(FontStyle.italic),
    );
    expect(_styleOf(tester, 'really')?.fontStyle, FontStyle.italic);
  });

  testWidgets('a notice is muted, a plain message is not', (tester) async {
    final colorScheme = await pumpMessages(tester, [
      _message(r'$notice', 'Build passed', ChatTextKind.notice),
      _message(r'$text', 'Thanks', ChatTextKind.text),
    ]);

    expect(
      _styleOf(tester, 'Build passed')?.color,
      colorScheme.onSurfaceVariant,
    );
    expect(_styleOf(tester, 'Thanks')?.color, colorScheme.onSurface);
    expect(_styleOf(tester, 'Thanks')?.fontStyle, isNot(FontStyle.italic));
  });
}
