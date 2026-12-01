import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/message_document.dart';
import 'package:meteor/pages/chat_room/message_text/message_text.dart';
import 'package:meteor/services/native/message_document_reader.dart';

/// Emotes with the documents Rust reads them into, which have room for the
/// sender. A test of `meteor-rules` keeps the file to what Rust reads.
const _emotesPath = 'test/pages/chat_room/emote_documents.json';

const _senders = [
  'Alice',
  'Bob <3',
  'A  B',
  ' led by a space',
  'tab\tand\nline',
  'x &amp; y',
  'nul\u0000l',
  '😀',
  '',
];

ChatMessage _emote(String sender, String html, {JsonEmote? document}) =>
    ChatMessage(
      id: r'$emote',
      senderId: '@sender:localhost',
      senderName: sender,
      body: 'plain',
      formattedBody: html,
      emoteDocument: document,
      content: TextContent.emote,
      timestamp: DateTime(2026, 11, 30),
    );

typedef JsonEmote = MessageEmoteDocumentData;

void main() {
  final emotes = (jsonDecode(File(_emotesPath).readAsStringSync()) as List)
      .cast<Map<String, Object?>>();
  final l10n = lookupAppLocalizations(const Locale('en'));

  JsonEmote emoteOf(Map<String, Object?> entry) =>
      MessageEmoteDocumentData.fromJson(
        entry['emote']! as Map<String, Object?>,
      );

  test('an emote is laid out like its HTML read with the sender in it', () {
    final differing = <String>[];
    for (final entry in emotes) {
      final html = entry['html']! as String;
      for (final sender in _senders) {
        final message = _emote(sender, html, document: emoteOf(entry));
        // What the app read while it built the bubble, before an emote
        // came with a document.
        final written = jsonEncode(
          describeMessageDocumentForTesting(
            readMessageDocument(message.bubbleFormattedBody(l10n)!)!,
          ),
        );
        final withRoom = jsonEncode(
          describeMessageDocumentForTesting(message.bubbleDocument(l10n)!),
        );
        if (withRoom != written) {
          differing.add(
            '${jsonEncode(html)} of ${jsonEncode(sender)}\n'
            '  read with the sender: $written\n'
            '  the sender written in: $withRoom',
          );
        }
      }
    }
    expect(emotes, hasLength(greaterThan(200)));
    expect(differing, isEmpty, reason: differing.join('\n'));
  });

  test('the line of an emote ends in its message in every language', () {
    // The sender is written where the message starts, so nothing of the
    // line may come after the message.
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      final line = l10n.messageEmote('Alice', 'waves');
      final sender = l10n.messageEmote('Alice', '');

      expect(line, '${sender}waves', reason: '$locale');
      expect(sender.trim(), isNotEmpty, reason: '$locale');
    }
  });

  test('only an emote with a document that has room for its sender shows '
      'one', () {
    final entry = emotes.firstWhere((entry) => entry['html'] == '<b>waves</b>');
    final text = ChatMessage(
      id: r'$text',
      senderId: '@sender:localhost',
      senderName: 'Alice',
      body: 'plain',
      formattedBody: '<b>waves</b>',
      emoteDocument: emoteOf(entry),
      timestamp: DateTime(2026, 11, 30),
    );

    expect(text.bubbleDocument(l10n), isNull);
    expect(_emote('Alice', '<b>waves</b>').bubbleDocument(l10n), isNull);
  });

  group('without anything that reads HTML', () {
    setUp(() => MessageDocumentCache.instance.clear());
    tearDown(() => MessageDocumentCache.instance.clear());

    Future<void> pump(WidgetTester tester, ChatMessage message) =>
        tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: MessageText(
                text: message.bubbleBody(l10n),
                formattedText: message.bubbleFormattedBody(l10n),
                document: message.bubbleDocument(l10n),
                style: const TextStyle(fontSize: 14),
              ),
            ),
          ),
        );

    String laidOut(WidgetTester tester) => tester
        .widgetList<RichText>(find.byType(RichText))
        .map((paragraph) => paragraph.text.toStringDeep())
        .join('\n');

    testWidgets('a formatted emote is laid out with its sender in front', (
      tester,
    ) async {
      const html =
          '<p><b>waves</b> at <a href="https://example.org/page">a page</a></p>';
      final entry = emotes.firstWhere((entry) => entry['html'] == html);
      final message = _emote('Bob <3', html, document: emoteOf(entry));
      expect(MessageDocumentCache.instance.readerForTesting, isNull);

      await pump(tester, message);
      final withRoom = laidOut(tester);

      expect(
        find.textContaining('* Bob <3 waves at a page', findRichText: true),
        findsOne,
      );
      expect(withRoom, contains('weight: 700'));
      expect(
        previewableLinkOf(
          message.bubbleBody(l10n),
          message.bubbleFormattedBody(l10n),
          formattedDocument: message.bubbleDocument(l10n),
        ),
        'https://example.org/page',
      );

      // The same paragraph, span for span, as when the HTML is read with
      // the sender in it.
      await tester.pumpWidget(const SizedBox());
      MessageDocumentCache.instance.clear();
      MessageDocumentCache.instance.readerForTesting = readMessageDocument;
      addTearDown(() => MessageDocumentCache.instance.readerForTesting = null);
      await pump(tester, _emote('Bob <3', html));

      expect(laidOut(tester), withRoom);
    });

    testWidgets('HTML that came with no document is shown as its plain '
        'text', (tester) async {
      final message = _emote('Bob', '<b>waves</b>');

      await pump(tester, message);

      expect(find.text('* Bob plain', findRichText: true), findsOne);
    });
  });
}
