import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/room_list/room_tile.dart';

import 'support/scenario.dart';
import 'support/test_homeserver.dart';

/// Well before the login, in a year the room list spells out.
final _invitedAt = DateTime(2024, 3, 9, 12);

const _syncPathEnding = 'org.matrix.simplified_msc3575/sync';

/// Dates every invite's member event to [_invitedAt], since a server only
/// stamps events with the present.
void _backdateInvites(TestHomeserver homeserver) {
  homeserver.requests.rewriteJsonAnswers(
    (request) => request.path.endsWith(_syncPathEnding),
    (answer) {
      final rooms = answer['rooms'] as Map<String, Object?>? ?? const {};
      for (final room in rooms.values.cast<Map<String, Object?>>()) {
        final inviteState = room['invite_state'] as List<Object?>? ?? const [];
        for (final event in inviteState.cast<Map<String, Object?>>()) {
          if (event['type'] == 'm.room.member') {
            event['origin_server_ts'] = _invitedAt.millisecondsSinceEpoch;
          }
        }
      }
    },
  );
}

void main() {
  scenario('an invite keeps the time it was sent after a new login', (
    scenario,
  ) async {
    final homeserver = scenario.homeserver;
    final me = await homeserver.register('me');
    final friend = await homeserver.register('friend');
    await friend.createRoom('Old invitation', invite: [me]);
    _backdateInvites(homeserver);

    final app = await scenario.launchApp(signedInAs: me);
    final invite = find.ancestor(
      of: find.text('Old invitation'),
      matching: find.byType(RoomTile),
    );
    await app.waitFor(invite);
    await app.waitFor(
      find.descendant(of: invite, matching: find.textContaining('2024')),
    );
    await app.shot('invite');
  });
}
