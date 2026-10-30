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
  const invite = RoomSummary(
    id: '!invite',
    name: 'Invite',
    isInvited: true,
    unreadCount: 1,
    unreadMentionsCount: 1,
  );
  const rooms = [read, unread, mention, marked, direct, invite];

  List<String> idsMatching(RoomListFilter filter) =>
      rooms.where(filter.matches).map((room) => room.id).toList();

  test('all shows every room', () {
    expect(idsMatching(RoomListFilter.all), rooms.map((room) => room.id));
  });

  test('unread includes manual marks but not invites', () {
    expect(idsMatching(RoomListFilter.unread), [
      '!unread',
      '!mention',
      '!marked',
    ]);
  });

  test('mentions only counts unread mentions', () {
    expect(idsMatching(RoomListFilter.mentions), ['!mention']);
  });

  test('direct shows direct chats', () {
    expect(idsMatching(RoomListFilter.direct), ['!direct']);
  });

  test('counts every selectable filter', () {
    expect(RoomListFilter.countsOf(rooms), {
      RoomListFilter.unread: 3,
      RoomListFilter.mentions: 1,
      RoomListFilter.direct: 1,
    });
  });
}
