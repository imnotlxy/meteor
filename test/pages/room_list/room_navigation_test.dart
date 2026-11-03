import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/room_list/room_navigation.dart';

RoomSummary _room(String id, {bool unread = false, bool invited = false}) =>
    RoomSummary(
      id: id,
      name: id,
      isInvited: invited,
      unreadCount: unread ? 1 : 0,
    );

void main() {
  final a = _room('a');
  final b = _room('b', unread: true);
  final c = _room('c', invited: true);
  final d = _room('d');
  final e = _room('e', unread: true);
  final all = [a, b, c, d, e];
  final order = [for (final room in all) room.id];

  RoomSummary? next(
    String? current, {
    List<RoomSummary>? shown,
    bool forward = true,
    bool unreadOnly = false,
  }) => adjacentRoom(
    shown: shown ?? all,
    order: order,
    currentRoomId: current,
    forward: forward,
    unreadOnly: unreadOnly,
  );

  test('without an open room, starts at the matching end', () {
    expect(next(null), a);
    expect(next(null, forward: false), e);
  });

  test('steps to the neighbour, skipping invites', () {
    expect(next('b'), d);
    expect(next('d', forward: false), b);
  });

  test('stops at the ends', () {
    expect(next('e'), isNull);
    expect(next('a', forward: false), isNull);
  });

  test('finds the next unread room and wraps around', () {
    expect(next('a', unreadOnly: true), b);
    expect(next('b', unreadOnly: true), e);
    expect(next('e', unreadOnly: true), b);
    expect(next('b', forward: false, unreadOnly: true), e);
  });

  test('never offers the open room as its own unread neighbour', () {
    expect(next('b', shown: [a, b, d], unreadOnly: true), isNull);
  });

  test('continues after an open room the filter hides', () {
    expect(next('b', shown: [a, d, e]), d);
    expect(next('b', shown: [a, d, e], forward: false), a);
  });
}
