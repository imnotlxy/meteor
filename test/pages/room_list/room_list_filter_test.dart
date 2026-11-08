import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_list_filter.dart';

void main() {
  const read = RoomSummary(id: '!read', name: 'Read');
  const unread = RoomSummary(id: '!unread', name: 'Unread', unreadCount: 3);
  const mention = RoomSummary(
    id: '!mention',
    name: 'Mention',
    unreadCount: 1,
    unreadMentionsCount: 1,
  );
  const marked = RoomSummary(
    id: '!marked',
    name: 'Marked',
    isMarkedUnread: true,
  );
  const direct = RoomSummary(id: '!direct', name: 'Direct', isDirect: true);
  const pinned = RoomSummary(id: '!pinned', name: 'Pinned', isPinned: true);
  const pinnedDirect = RoomSummary(
    id: '!pinnedDirect',
    name: 'Pinned direct',
    isPinned: true,
    isDirect: true,
  );
  const low = RoomSummary(
    id: '!low',
    name: 'Low',
    isLowPriority: true,
    unreadCount: 2,
  );
  // Left with both tags by another client or a write that stopped half way.
  const both = RoomSummary(
    id: '!both',
    name: 'Both',
    isPinned: true,
    isLowPriority: true,
  );
  const invite = RoomSummary(
    id: '!invite',
    name: 'Invite',
    isInvited: true,
    unreadCount: 1,
    unreadMentionsCount: 1,
  );
  const directInvite = RoomSummary(
    id: '!directInvite',
    name: 'Direct invite',
    isInvited: true,
    isDirect: true,
  );
  const rooms = [
    read,
    unread,
    mention,
    marked,
    direct,
    pinned,
    pinnedDirect,
    low,
    both,
    invite,
    directInvite,
  ];

  List<String> idsMatching(Set<RoomListFilter> filters) => rooms
      .where((room) => RoomListFilter.matchAll(filters, room))
      .map((room) => room.id)
      .toList();

  test('no filter shows every room', () {
    expect(idsMatching({}), rooms.map((room) => room.id));
  });

  test('unread includes manual marks but not invites', () {
    expect(idsMatching({RoomListFilter.unread}), [
      '!unread',
      '!mention',
      '!marked',
      '!low',
    ]);
  });

  test('mentions only counts unread mentions', () {
    expect(idsMatching({RoomListFilter.mentions}), ['!mention']);
  });

  test('direct and rooms split the joined rooms, as in Element X', () {
    expect(idsMatching({RoomListFilter.direct}), ['!direct', '!pinnedDirect']);
    expect(idsMatching({RoomListFilter.rooms}), [
      '!read',
      '!unread',
      '!mention',
      '!marked',
      '!pinned',
      '!low',
      '!both',
    ]);
  });

  test('a room with both tags is pinned, not low priority', () {
    expect(idsMatching({RoomListFilter.pinned}), [
      '!pinned',
      '!pinnedDirect',
      '!both',
    ]);
    expect(idsMatching({RoomListFilter.lowPriority}), ['!low']);
  });

  test('invites shows only invites', () {
    expect(idsMatching({RoomListFilter.invites}), ['!invite', '!directInvite']);
  });

  test('selected filters all have to match', () {
    expect(idsMatching({RoomListFilter.pinned, RoomListFilter.direct}), [
      '!pinnedDirect',
    ]);
    expect(idsMatching({RoomListFilter.unread, RoomListFilter.lowPriority}), [
      '!low',
    ]);
  });

  test('picking a filter lets go of those that could match nothing along '
      'with it, and picking it again of itself', () {
    Set<RoomListFilter> pick(Iterable<RoomListFilter> filters) =>
        filters.fold({}, RoomListFilter.toggle);

    expect(pick([RoomListFilter.unread, RoomListFilter.direct]), {
      RoomListFilter.unread,
      RoomListFilter.direct,
    });
    expect(pick([RoomListFilter.direct, RoomListFilter.rooms]), {
      RoomListFilter.rooms,
    });
    expect(pick([RoomListFilter.pinned, RoomListFilter.lowPriority]), {
      RoomListFilter.lowPriority,
    });
    expect(
      pick([
        RoomListFilter.unread,
        RoomListFilter.pinned,
        RoomListFilter.direct,
        RoomListFilter.invites,
      ]),
      {RoomListFilter.invites},
    );
    expect(pick([RoomListFilter.direct, RoomListFilter.invites]), {
      RoomListFilter.invites,
    });
    expect(pick([RoomListFilter.invites, RoomListFilter.rooms]), {
      RoomListFilter.rooms,
    });
    expect(pick([RoomListFilter.invites, RoomListFilter.mentions]), {
      RoomListFilter.mentions,
    });
    expect(pick([RoomListFilter.unread, RoomListFilter.unread]), isEmpty);
  });

  test('no two filters that exclude each other can both match a room', () {
    for (final filter in RoomListFilter.values) {
      for (final other in RoomListFilter.values) {
        expect(filter.excludes(other), other.excludes(filter));
        if (filter.excludes(other)) {
          expect(idsMatching({filter, other}), isEmpty);
        }
      }
    }
  });

  test('rules out the same pairs as Element X iOS', () {
    // RoomListFilterModels.swift `incompatibleFilters`, with favourites as
    // pinned and people as direct.
    const elementX = {
      RoomListFilter.direct: {RoomListFilter.rooms, RoomListFilter.invites},
      RoomListFilter.rooms: {RoomListFilter.direct, RoomListFilter.invites},
      RoomListFilter.unread: {RoomListFilter.invites},
      RoomListFilter.mentions: {RoomListFilter.invites},
      RoomListFilter.pinned: {
        RoomListFilter.invites,
        RoomListFilter.lowPriority,
      },
      RoomListFilter.invites: {
        RoomListFilter.rooms,
        RoomListFilter.direct,
        RoomListFilter.unread,
        RoomListFilter.mentions,
        RoomListFilter.pinned,
        RoomListFilter.lowPriority,
      },
      RoomListFilter.lowPriority: {
        RoomListFilter.pinned,
        RoomListFilter.invites,
      },
    };
    for (final filter in RoomListFilter.values) {
      expect(
        RoomListFilter.values.where(filter.excludes).toSet(),
        elementX[filter],
        reason: '$filter',
      );
    }
  });

  test('counts the unread, mention and invite filters', () {
    expect(RoomListFilter.countsOf(rooms), {
      RoomListFilter.unread: 4,
      RoomListFilter.mentions: 1,
      RoomListFilter.invites: 2,
    });
  });
}
