import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/forward_result.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/forward_message_page.dart';

void main() {
  group('forwardTargetRooms', () {
    test('excludes invites and spaces and puts pinned chats first', () {
      final rooms = forwardTargetRooms([
        const RoomSummary(id: '!a', name: 'Alpha'),
        const RoomSummary(id: '!invite', name: 'Invite', isInvited: true),
        const RoomSummary(id: '!space', name: 'Space', isSpace: true),
        const RoomSummary(id: '!pinned', name: 'Zulu', isPinned: true),
      ]);

      expect(rooms.map((room) => room.id), ['!pinned', '!a']);
    });
  });

  group('describeForwardResult', () {
    final l10n = lookupAppLocalizations(const Locale('en'));
    const names = {'!family': 'Family', '!club': 'Photography Club'};

    test('names the chat when forwarding to a single one', () {
      final result = ForwardMessagesResult.fromJson({
        'targets': [
          {'roomId': '!family', 'forwardedCount': 3, 'error': null},
        ],
        'skippedEventIds': <Object>[],
      });

      expect(
        describeForwardResult(l10n, result, names),
        'Forwarded to Family.',
      );
    });

    test('reports chats that failed alongside the successful ones', () {
      const result = ForwardMessagesResult(
        targets: [
          ForwardTargetResult(roomId: '!family', forwardedCount: 2),
          ForwardTargetResult(
            roomId: '!club',
            forwardedCount: 0,
            error: 'Forbidden',
          ),
        ],
        skippedEventIds: [r'$gone'],
      );

      expect(
        describeForwardResult(l10n, result, names),
        "Forwarded to 1 of 2 chats. Couldn't forward to Photography Club. "
        '1 message could not be forwarded.',
      );
    });

    test('includes the localized reason when the only target failed', () {
      const result = ForwardMessagesResult(
        targets: [
          ForwardTargetResult(
            roomId: '!club',
            forwardedCount: 0,
            error: 'Failed to forward message: [403 / M_FORBIDDEN] Nope',
            errorCode: HubErrorCode.forbidden,
          ),
        ],
      );

      expect(
        describeForwardResult(l10n, result, names),
        "Couldn't forward to Photography Club: Not allowed",
      );
    });

    test('never shows the raw error of an uncategorized failure', () {
      const result = ForwardMessagesResult(
        targets: [
          ForwardTargetResult(
            roomId: '!club',
            forwardedCount: 0,
            error: 'You are not a member of this room',
            errorCode: HubErrorCode.unknown,
          ),
        ],
      );

      expect(
        describeForwardResult(l10n, result, names),
        "Couldn't forward to Photography Club",
      );
    });
  });
}
