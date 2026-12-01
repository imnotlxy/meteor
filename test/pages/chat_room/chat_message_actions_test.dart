import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/media_preview_config.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/chat_room/bubble/message_bubble.dart';
import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/pages/chat_room/chat_room_parts.dart';
import 'package:meteor/pages/chat_room/message_menu_actions.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/media_preview_policy.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';
import 'package:meteor/services/permalinks/matrix_link_router.dart';

import '../../support/builders.dart';
import '../../support/chat_room_parts.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

ChatMessage _message(
  int index, {
  bool isMe = true,
  ChatMessageSendState? sendState,
  String? transactionId,
}) => chatMessage(
  id: 'm$index',
  eventId: sendState == null ? '\$m$index' : null,
  senderId: isMe ? '@me:localhost' : '@ann:localhost',
  senderName: isMe ? 'Me' : 'Ann',
  body: 'message $index',
  isMe: isMe,
  canDelete: true,
  canEdit: isMe,
  canForward: true,
  canPin: true,
  sendState: sendState,
  transactionId: transactionId,
  timestamp: DateTime(2026, 11, 20, 10, index),
);

class _LinkRecorder implements MatrixLinkHandler {
  final List<MatrixRoomLink> opened = [];

  @override
  void openRoomLink(MatrixRoomLink link) => opened.add(link);

  @override
  void openUserLink(MatrixUserLink link) {}
}

/// What the user does with a message runs with no page around it: the
/// stand-in for the page answers the questions a dialog would ask, and keeps
/// what the actions told the user.
void main() {
  late FakeNative native;
  late FakeChatRoomEffects effects;
  late List<String> clipboard;

  setUp(() {
    native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    effects = FakeChatRoomEffects();
    clipboard = [];
    TestWidgetsFlutterBinding.ensureInitialized();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            final data = call.arguments as Map<Object?, Object?>;
            clipboard.add(data['text']! as String);
          }
          return null;
        });
  });
  tearDown(() {
    MeteorNative.instanceForTesting = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<ChatRoomParts> open(
    WidgetTester tester, {
    List<ChatMessage>? messages,
    String? threadRootEventId,
    String? directUserId,
    DirectPartner? directPartner,
    bool disposesAtEnd = true,
  }) async {
    final parts = openChatRoomParts(
      effects: effects,
      live: FakeTimeline(
        messages: messages ?? [_message(0), _message(1), _message(2)],
      ),
      threadRootEventId: threadRootEventId,
      directUserId: directUserId,
      directPartner: directPartner,
      disposesAtEnd: disposesAtEnd,
    );
    await tester.pump();
    return parts;
  }

  Future<void> run(
    ChatRoomParts parts,
    ChatMessage message,
    MessageMenuAction action,
  ) => parts.messageActions.rowActions.runMenuAction(message, action);

  group('deleting a message', () {
    testChatRoomParts('asks first, then deletes it', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(1), MessageMenuAction.delete);

      expect(effects.deletionCounts, [1]);
      expect(native.argsOf('delete_message').single['eventId'], r'$m1');
      expect(effects.failures, isEmpty);
    });

    testChatRoomParts('does nothing when the user says no', (tester) async {
      final parts = await open(tester);
      effects.confirmsDeletion = false;

      await run(parts, _message(1), MessageMenuAction.delete);

      expect(effects.deletionCounts, [1]);
      expect(native.argsOf('delete_message'), isEmpty);
    });

    testChatRoomParts('tells of the failure, and the message is no longer '
        'one the user is deleting', (tester) async {
      final parts = await open(tester);
      native.responses['delete_message'] = commandFailure('refused');

      await run(parts, _message(1), MessageMenuAction.delete);

      final failure = effects.failures.single;
      expect(failure.failure, RoomFailure.deleteMessage);
      expect(failure.error?.details, 'refused');
      expect(parts.messageActions.ownDeletions.settle(r'$m1'), isNull);
    });

    testChatRoomParts('does nothing once the parts are gone, however the '
        'user answers then', (tester) async {
      final parts = await open(tester, disposesAtEnd: false);
      effects.deletionGate = Completer();
      final deleting = run(parts, _message(1), MessageMenuAction.delete);
      await tester.idle();

      parts.dispose(keepTimelineOpen: false);
      effects.deletionGate!.complete();
      await deleting;

      expect(native.argsOf('delete_message'), isEmpty);
    });
  });

  group('the selected messages', () {
    testChatRoomParts('are deleted together after one question, which tells '
        'how many', (tester) async {
      final parts = await open(tester);
      final actions = parts.messageActions;
      actions.selection
        ..start(_message(0))
        ..toggle(_message(2));

      await actions.deleteSelected();

      expect(effects.deletionCounts, [2]);
      expect([
        for (final args in native.argsOf('delete_message')) args['eventId'],
      ], unorderedEquals([r'$m0', r'$m2']));
      expect(actions.selection.isActive, isFalse);
      expect(effects.notices.single, (
        notice: RoomNotice.messagesDeleted,
        count: 2,
      ));
    });

    testChatRoomParts('that could not be deleted are counted for the user', (
      tester,
    ) async {
      final parts = await open(tester);
      final actions = parts.messageActions;
      actions.selection
        ..start(_message(0))
        ..toggle(_message(1))
        ..toggle(_message(2));
      native.responses['delete_message'] = (Map<String, Object?> args) =>
          args['eventId'] == r'$m1' ? commandFailure('refused') : null;

      await actions.deleteSelected();

      expect(effects.deletionFailures, (total: 3, failed: 1));
      expect(effects.notices, isEmpty);
    });

    testChatRoomParts('are copied, which ends the selection and tells how '
        'many', (tester) async {
      final parts = await open(tester);
      final actions = parts.messageActions;
      actions.selection
        ..start(_message(0))
        ..toggle(_message(1));

      await actions.copySelected();

      expect(clipboard.single, contains('message 0'));
      expect(clipboard.single, contains('message 1'));
      expect(actions.selection.isActive, isFalse);
      expect(effects.notices.single, (
        notice: RoomNotice.messagesCopied,
        count: 2,
      ));
    });

    testChatRoomParts('stay selected when forwarding them was cancelled', (
      tester,
    ) async {
      final parts = await open(tester);
      final actions = parts.messageActions;
      actions.selection.start(_message(0));

      await actions.forwardSelected();
      expect(effects.forwarded.single.single.id, 'm0');
      expect(actions.selection.isActive, isTrue);
      expect(effects.forwardSummaries, isEmpty);

      effects.forwardSummary = 'Forwarded to Ann';
      await actions.forwardSelected();
      expect(actions.selection.isActive, isFalse);
      expect(effects.forwardSummaries, ['Forwarded to Ann']);
    });

    testChatRoomParts('are let go by Escape only while nothing covers the '
        'page', (tester) async {
      final parts = await open(tester);
      final selection = parts.messageActions.selection..start(_message(0));

      effects.isOnTopRoute = false;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(selection.isActive, isTrue);

      effects.isOnTopRoute = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(selection.isActive, isFalse);
    });
  });

  group('the menu of a message', () {
    testChatRoomParts('replies and edits in the composer', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(0, isMe: false), MessageMenuAction.reply);
      expect(parts.composer.replyingToMessage?.id, 'm0');

      await run(parts, _message(1), MessageMenuAction.edit);
      await tester.pump();
      expect(parts.composer.editingMessage?.id, 'm1');
      expect(parts.composer.textController.text, 'message 1');
    });

    testChatRoomParts('copies the text and says so', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(1), MessageMenuAction.copy);

      expect(clipboard, ['message 1']);
      expect(effects.notices.single.notice, RoomNotice.messageCopied);
    });

    testChatRoomParts('forwards the message and passes on what the page '
        'says of it', (tester) async {
      final parts = await open(tester);
      effects.forwardSummary = 'Forwarded to Ann';

      await run(parts, _message(1), MessageMenuAction.forward);

      expect(effects.forwarded.single.single.id, 'm1');
      expect(effects.forwardSummaries, ['Forwarded to Ann']);
    });

    testChatRoomParts('starts a selection with the message', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(1), MessageMenuAction.select);

      expect(parts.isSelecting, isTrue);
      expect(parts.messageActions.selection.isSelected('m1'), isTrue);
    });

    testChatRoomParts('reports the message for the reason given, or for '
        'none', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(0, isMe: false), MessageMenuAction.report);
      expect(native.argsOf('report_message'), isEmpty);

      effects.reportReason = '';
      await run(parts, _message(0, isMe: false), MessageMenuAction.report);
      expect(native.argsOf('report_message').single['reason'], isNull);
      expect(effects.notices.single.notice, RoomNotice.messageReported);

      effects.reportReason = 'spam';
      native.responses['report_message'] = commandFailure('refused');
      await run(parts, _message(0, isMe: false), MessageMenuAction.report);
      expect(native.argsOf('report_message').last['reason'], 'spam');
      expect(effects.failures.single.failure, RoomFailure.reportMessage);
      expect(effects.notices, hasLength(1));
    });

    testChatRoomParts('pins and unpins, telling of a failure', (tester) async {
      final parts = await open(tester);

      await run(parts, _message(1), MessageMenuAction.pin);
      expect(native.argsOf('pin_message').single['eventId'], r'$m1');
      expect(effects.failures, isEmpty);

      native.responses['unpin_message'] = commandFailure('refused');
      await run(parts, _message(1), MessageMenuAction.unpin);
      expect(effects.failures.single.failure, RoomFailure.unpinMessage);
      expect(RoomFailure.unpinMessage.visibility.name, 'essential');
    });

    testChatRoomParts('copies a link to the message, and says so even when '
        'the parts are gone by then', (tester) async {
      final parts = await open(tester, disposesAtEnd: false);
      native.responses['room_permalink'] = {
        'roomId': '!room:localhost',
        'alias': null,
        'via': <String>['localhost'],
      };
      native.gates['room_permalink'] = Completer();
      final copying = run(parts, _message(1), MessageMenuAction.copyLink);
      await tester.idle();

      parts.dispose(keepTimelineOpen: false);
      native.gates['room_permalink']!.complete();
      await copying;

      expect(clipboard.single, endsWith('/%24m1?via=localhost'));
      expect(effects.notices.single.notice, RoomNotice.permalinkCopied);
      expect(effects.lastingReportCount, 1);
    });

    testChatRoomParts('opens a thread to reply in, but not from within a '
        'thread', (tester) async {
      final parts = await open(tester);
      await run(parts, _message(1), MessageMenuAction.replyInThread);
      expect(effects.openedThreads.single, (
        rootEventId: r'$m1',
        focusComposer: true,
        jumpToEventId: null,
      ));
    });

    testChatRoomParts('opens no thread from within a thread', (tester) async {
      final parts = await open(tester, threadRootEventId: r'$root');
      expect(parts.messageActions.rowActions.canOpenThreads, isFalse);

      await run(parts, _message(1), MessageMenuAction.replyInThread);

      expect(effects.openedThreads, isEmpty);
    });

    testChatRoomParts('shows the text for selecting, from where it is copied '
        'or quoted in a reply', (tester) async {
      final parts = await open(tester);
      effects
        ..copiesAllSelectableText = true
        ..repliesWithSelectedText = 'sage 1';

      await run(parts, _message(1), MessageMenuAction.selectText);
      await tester.idle();

      expect(effects.messagesShownForSelecting.single.id, 'm1');
      expect(effects.couldReplyWithSelectedText, isTrue);
      expect(clipboard, ['message 1']);
      expect(parts.composer.replyingToMessage?.id, 'm1');
      expect(parts.composer.textController.text, contains('sage 1'));
    });

    testChatRoomParts('shows the source and the edit history through the '
        'page', (tester) async {
      final parts = await open(tester);
      native.responses['message_edit_history'] = {
        'versions': <Object>[],
        'isComplete': true,
      };
      effects.profileOpenedFromEditHistory = '@ann:localhost';

      await run(parts, _message(1), MessageMenuAction.viewSource);
      await run(parts, _message(1), MessageMenuAction.viewEditHistory);

      expect(effects.shownEventSources, [r'$m1']);
      expect(native.argsOf('message_edit_history').single['eventId'], r'$m1');
      expect(effects.openedProfiles, ['@ann:localhost']);
      expect(effects.pendingEditsOfShownHistories, [null]);
    });

    testChatRoomParts('shows the edit history with the edit that is still '
        'on its way', (tester) async {
      final edited = chatMessage(
        id: 'm1',
        eventId: r'$m1',
        body: 'message 1, changed',
        isMe: true,
        isEdited: true,
      );
      final parts = await open(tester, messages: [_message(0), edited]);
      native.responses['message_edit_history'] = {
        'versions': <Object>[],
        'isComplete': true,
      };

      await run(parts, edited, MessageMenuAction.viewEditHistory);

      expect(effects.pendingEditsOfShownHistories.single, same(edited));
      expect(
        native.argsOf('message_edit_history').single['shownEditEventId'],
        isNull,
      );
    });

    testChatRoomParts('answers in the direct chat with the sender, quoting '
        'what the page says of a message without text', (tester) async {
      final photo = chatMessage(
        id: 'm5',
        eventId: r'$m5',
        senderId: '@ann:localhost',
        senderName: 'Ann',
        content: const ImageContent(
          ChatImage(source: 'mxc://localhost/photo', width: 200, height: 150),
        ),
      );
      final links = _LinkRecorder();
      MatrixLinkRouter.instance.attach(links);
      addTearDown(() {
        MatrixLinkRouter.instance.detach(links);
        return ComposerDraftRegistry.instance.clear();
      });
      final parts = await open(tester, messages: [_message(0), photo]);
      native.responses
        ..['room_permalink'] = {
          'roomId': '!room:localhost',
          'alias': null,
          'via': <String>['localhost'],
        }
        ..['create_direct_chat'] = '!ann:localhost';

      await run(parts, photo, MessageMenuAction.replyPrivately);

      expect(effects.messagesStoodFor.single, same(photo));
      expect(links.opened.single.roomIdOrAlias, '!ann:localhost');
      final draft = native.argsOf('save_composer_draft').single;
      expect(draft['roomId'], '!ann:localhost');
      expect(
        (draft['draft']! as Map<String, Object?>)['plainText'],
        contains('a message'),
      );
      expect(
        native.argsOf('create_direct_chat').single['userId'],
        '@ann:localhost',
      );
      expect(effects.failures, isEmpty);
    });

    testChatRoomParts('does nothing once the parts are gone', (tester) async {
      final parts = await open(tester, disposesAtEnd: false);
      final rowActions = parts.messageActions.rowActions;
      parts.dispose(keepTimelineOpen: false);

      await rowActions.runMenuAction(_message(1), MessageMenuAction.delete);
      rowActions
        ..openThread(r'$m1')
        ..openUserProfile(_message(1))
        ..toggleReaction(r'$m1', '👍');

      expect(effects.deletionCounts, isEmpty);
      expect(effects.openedThreads, isEmpty);
      expect(effects.openedProfiles, isEmpty);
      expect(native.argsOf('toggle_reaction'), isEmpty);
    });
  });

  group('a reaction', () {
    testChatRoomParts('is pending from the tap until the hub answered', (
      tester,
    ) async {
      final parts = await open(tester);
      final actions = parts.messageActions;
      native.responses['toggle_reaction'] = true;
      native.gates['toggle_reaction'] = Completer();
      final revision = actions.interactionRevision;
      var notified = 0;
      actions.addListener(() => notified++);

      actions.rowActions.toggleReaction(r'$m1', '👍');
      expect(actions.rowActions.isReactionTogglePending(r'$m1', '👍'), isTrue);
      expect(actions.interactionRevision, revision + 1);
      expect(notified, 1);

      // A second tap meanwhile asks for nothing more.
      actions.rowActions.toggleReaction(r'$m1', '👍');
      native.gates['toggle_reaction']!.complete();
      await tester.idle();

      expect(native.argsOf('toggle_reaction'), hasLength(1));
      expect(actions.rowActions.isReactionTogglePending(r'$m1', '👍'), isFalse);
      expect(actions.interactionRevision, revision + 2);
      expect(notified, 2);
      expect(effects.failures, isEmpty);
    });

    testChatRoomParts('that failed is told of', (tester) async {
      final parts = await open(tester);
      native.responses['toggle_reaction'] = commandFailure('refused');

      parts.messageActions.rowActions.toggleReaction(r'$m1', '👍');
      await tester.idle();

      expect(effects.failures.single.failure, RoomFailure.reaction);
      expect(
        parts.messageActions.rowActions.isReactionTogglePending(r'$m1', '👍'),
        isFalse,
      );
    });
  });

  group('a poll', () {
    testChatRoomParts('is ended only once the user confirmed it', (
      tester,
    ) async {
      final parts = await open(tester);
      final rowActions = parts.messageActions.rowActions;

      effects.confirmsEndPoll = false;
      rowActions.endPoll(r'$poll');
      await tester.idle();
      expect(native.argsOf('end_poll'), isEmpty);

      effects.confirmsEndPoll = true;
      rowActions.endPoll(r'$poll');
      await tester.idle();
      expect(native.argsOf('end_poll').single['pollEventId'], r'$poll');
    });

    testChatRoomParts('is sent by the dialog that asks for it', (tester) async {
      final parts = await open(tester);
      effects.pollToCreate = (
        question: 'Lunch?',
        answers: ['Yes', 'No'],
        hideResultsUntilClosed: false,
        maxSelections: 1,
      );

      await parts.messageActions.createPoll();

      expect(native.argsOf('send_poll').single['question'], 'Lunch?');
      expect(effects.asked, contains('createPoll'));
    });

    testChatRoomParts('is edited in a dialog that follows the poll as the '
        'room has it, and sends the change itself', (tester) async {
      ChatMessage poll({required bool hasVotes}) => chatMessage(
        id: 'p1',
        eventId: r'$p1',
        body: 'Lunch?',
        isMe: true,
        canEdit: true,
        content: PollContent(
          ChatPoll(
            question: 'Lunch?',
            answers: const [
              ChatPollAnswer(id: 'a', text: 'Noodles'),
              ChatPollAnswer(id: 'b', text: 'Rice'),
            ],
            hasVotes: hasVotes,
          ),
        ),
      );
      final live = FakeTimeline(messages: [poll(hasVotes: false)]);
      final parts = openChatRoomParts(effects: effects, live: live);
      await tester.pump();
      native.responses['edit_poll'] = 'sent';
      effects.pollEdit = (
        question: 'Dinner?',
        answers: ['Noodles', 'Rice'],
        hideResultsUntilClosed: false,
        maxSelections: 1,
      );

      await run(parts, poll(hasVotes: false), MessageMenuAction.edit);

      expect(effects.asked, ['editPoll']);
      expect(parts.composer.editingMessage, isNull);
      final edit = native.argsOf('edit_poll').single;
      expect(edit['pollEventId'], r'$p1');
      expect(edit['question'], 'Dinner?');
      final followed = effects.editedPolls.single;
      expect(followed.value?.hasVotes, isFalse);

      live.replaceMessages([poll(hasVotes: true)]);
      await tester.pump();
      expect(followed.value?.hasVotes, isTrue);
    });

    testChatRoomParts('vote that failed is told of in passing', (tester) async {
      final parts = await open(tester);
      native.responses['toggle_poll_answer'] = commandFailure('refused');

      parts.messageActions.rowActions.votePoll(r'$poll', 'a');
      await tester.idle();

      expect(effects.failures.single.failure, RoomFailure.vote);
      expect(RoomFailure.vote.visibility.name, 'visible');
    });
  });

  group('an unsent message', () {
    testChatRoomParts('is sent again or dropped by its transaction', (
      tester,
    ) async {
      final unsent = _message(
        3,
        sendState: ChatMessageSendState.failed,
        transactionId: 'txn3',
      );
      final parts = await open(tester, messages: [_message(0), unsent]);
      final rowActions = parts.messageActions.rowActions;

      await rowActions.resolveUnsentMessage(unsent, UnsentMessageAction.retry);
      expect(native.argsOf('retry_message').single['transactionId'], 'txn3');

      native.responses['discard_unsent_message'] = commandFailure('refused');
      await rowActions.resolveUnsentMessage(
        unsent,
        UnsentMessageAction.discard,
      );
      expect(effects.failures.single.failure, RoomFailure.discardMessage);
    });
  });

  group('a picture', () {
    ChatMessage picture(int index) => chatMessage(
      id: 'i$index',
      eventId: '\$i$index',
      senderId: '@ann:localhost',
      senderName: 'Ann',
      content: ImageContent(
        ChatImage(source: 'mxc://localhost/i$index', width: 200, height: 150),
      ),
    );

    testChatRoomParts('opens in a gallery of the pictures shown, at itself '
        'and out of the thumbnails the rows registered', (tester) async {
      MediaPreviewPolicy.instance.config.value = const MediaPreviewConfig();
      addTearDown(MediaPreviewPolicy.instance.clear);
      final parts = await open(
        tester,
        messages: [picture(0), _message(1), picture(2)],
      );

      parts.messageActions.rowActions.openImage(picture(2));

      final gallery = effects.openedGalleries.single;
      expect(
        [for (final image in gallery.images) image.messageId],
        ['i0', 'i2'],
      );
      expect(gallery.initialIndex, 1);
      expect(gallery.thumbnails, same(parts.messageActions.galleryThumbnails));
    });
  });

  group('a sender', () {
    const withAnn = DirectPartner(userId: '@ann:localhost', isPresent: true);
    const annGone = DirectPartner(userId: '@ann:localhost', isPresent: false);

    testChatRoomParts('opens as a profile, known to be the one of a direct '
        'chat', (tester) async {
      final parts = await open(
        tester,
        directUserId: '@ann:localhost',
        directPartner: withAnn,
      );

      parts.messageActions.rowActions.openUserProfile(_message(0, isMe: false));

      expect(effects.openedProfiles, ['@ann:localhost']);
      final profile = effects.profiles.single;
      expect(profile.displayName, 'Ann');
      expect(profile.avatarUrl, isNull);
      expect(profile.isFromDirectChat(), isTrue);
    });

    testChatRoomParts('who left the direct chat opens as a profile that is '
        'not of it', (tester) async {
      final parts = await open(
        tester,
        directUserId: '@ann:localhost',
        directPartner: annGone,
      );

      parts.messageActions.rowActions.openUserProfile(_message(0, isMe: false));

      expect(effects.profiles.single.userId, '@ann:localhost');
      expect(effects.profiles.single.isFromDirectChat(), isFalse);
    });

    testChatRoomParts('of a room that is no direct chat, or who is not the '
        'one a direct chat is with, opens as a profile that is of none', (
      tester,
    ) async {
      final room = await open(tester);
      room.messageActions.rowActions.openUserProfile(_message(0, isMe: false));
      expect(effects.profiles.single.isFromDirectChat(), isFalse);

      closeChatRoomParts();
      final direct = await open(
        tester,
        directUserId: '@ann:localhost',
        directPartner: withAnn,
      );
      direct.messageActions.rowActions.openUserProfileByUserId(
        '@bob:localhost',
      );
      expect(effects.profiles.last.userId, '@bob:localhost');
      expect(effects.profiles.last.displayName, '@bob:localhost');
      expect(effects.profiles.last.isFromDirectChat(), isFalse);
    });

    testChatRoomParts('whose profile stays open is known to have left the '
        'direct chat or come back to it since, however it was opened', (
      tester,
    ) async {
      final parts = await open(
        tester,
        directUserId: '@ann:localhost',
        directPartner: withAnn,
      );
      parts.messageActions.rowActions
        ..openUserProfile(_message(0, isMe: false))
        ..openUserProfileByUserId('@ann:localhost');
      expect(effects.openedProfiles, ['@ann:localhost', '@ann:localhost']);
      bool isFromDirectChat(OpenedProfile profile) =>
          profile.isFromDirectChat();
      expect(effects.profiles.map(isFromDirectChat), [true, true]);

      parts.directPartner = annGone;
      expect(effects.profiles.map(isFromDirectChat), [false, false]);

      parts.directPartner = withAnn;
      expect(effects.profiles.map(isFromDirectChat), [true, true]);
    });

    testChatRoomParts('can be answered in private except in their own '
        'direct chat', (tester) async {
      final room = await open(tester);
      expect(room.messageActions.rowActions.canReplyPrivately, isTrue);
    });

    testChatRoomParts('cannot be answered in private from their direct '
        'chat', (tester) async {
      final direct = await open(tester, directUserId: '@ann:localhost');
      expect(direct.messageActions.rowActions.canReplyPrivately, isFalse);
    });
  });
}
