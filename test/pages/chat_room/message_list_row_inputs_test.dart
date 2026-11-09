import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/room_thread.dart';
import 'package:meteor/pages/chat_room/message_list/message_list.dart';
import 'package:meteor/pages/chat_room/message_selection_controller.dart';

import '../../support/silent_native.dart';

final _threadRoot = ChatMessage(
  id: 'root',
  eventId: r'$root',
  senderId: '@dana:localhost',
  senderName: 'Dana',
  body: 'Thread root',
  timestamp: DateTime(2026, 1, 1, 10),
  threadSummary: const ChatThreadSummary(replyCount: 2),
);

void main() {
  useSilentNative();

  testWidgets('a cached row calls the thread callback the list has now', (
    tester,
  ) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    final selection = MessageSelectionController();
    addTearDown(selection.dispose);
    final opened = <String>[];
    Widget list(String caller) => MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      home: Scaffold(
        body: messageListForTesting(
          messages: [_threadRoot],
          scrollController: scrollController,
          selection: selection,
          onOpenThread: (eventId) => opened.add('$caller $eventId'),
        ),
      ),
    );

    await tester.pumpWidget(list('first'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(list('second'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 replies'));
    await tester.pumpAndSettle();

    expect(opened, [r'second $root']);
  });

  testWidgets('the unread divider leaving keeps the selection under it', (
    tester,
  ) async {
    final scrollController = ScrollController();
    addTearDown(scrollController.dispose);
    final selection = MessageSelectionController();
    addTearDown(selection.dispose);
    final firstUnread = ChatMessage(
      id: 'unread',
      eventId: r'$unread',
      senderId: '@dana:localhost',
      senderName: 'Dana',
      body: 'First unread',
      timestamp: DateTime(2026, 1, 1, 10, 1),
    );
    Widget list({String? unreadDividerMessageId}) => MaterialApp(
      localizationsDelegates: appLocalizationsDelegates,
      supportedLocales: appSupportedLocales,
      home: Scaffold(
        body: messageListForTesting(
          messages: [_threadRoot, firstUnread],
          scrollController: scrollController,
          selection: selection,
          onOpenThread: (_) {},
          unreadDividerMessageId: unreadDividerMessageId,
        ),
      ),
    );
    final selectableText = find.ancestor(
      of: find.textContaining('First unread', findRichText: true),
      matching: find.byType(SelectableRegion),
    );

    await tester.pumpWidget(list(unreadDividerMessageId: 'unread'));
    await tester.pumpAndSettle();
    final selectionState = tester.state(selectableText);
    await tester.pumpWidget(list());
    await tester.pumpAndSettle();

    expect(tester.state(selectableText), same(selectionState));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
}
