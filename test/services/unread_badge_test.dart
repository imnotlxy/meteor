import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/app_icon_badge.dart';
import 'package:meteor/services/unread_badge.dart';

class _RecordingIcon implements AppIconBadge {
  final List<(int, String)> shown = [];

  @override
  bool get isSetByPushes => false;

  @override
  Future<void> show(int count, {required String description}) async {
    shown.add((count, description));
  }
}

RoomSummary _room(
  String id, {
  int unread = 0,
  int mentions = 0,
  bool markedUnread = false,
  RoomNotificationMode mode = RoomNotificationMode.allMessages,
}) => RoomSummary(
  id: id,
  name: id,
  unreadCount: unread,
  unreadMentionsCount: mentions,
  isMarkedUnread: markedUnread,
  notificationMode: mode,
);

void main() {
  group('unreadBadgeCount', () {
    test('counts every unread message of a room on all messages', () {
      expect(unreadBadgeCount(_room('!a', unread: 4, mentions: 1)), 4);
    });

    test('counts a mention that did not notify as well', () {
      expect(unreadBadgeCount(_room('!a', mentions: 2)), 2);
    });

    test('counts only the mentions of a mentions only room', () {
      final room = _room(
        '!a',
        unread: 4,
        mentions: 1,
        mode: RoomNotificationMode.mentionsOnly,
      );
      expect(unreadBadgeCount(room), 1);
    });

    test('counts nothing of a muted room, mentions included', () {
      final room = _room(
        '!a',
        unread: 4,
        mentions: 1,
        mode: RoomNotificationMode.mute,
      );
      expect(unreadBadgeCount(room), 0);
    });

    test('does not count the mark as unread', () {
      expect(unreadBadgeCount(_room('!a', markedUnread: true)), 0);
    });
  });

  group('UnreadBadge', () {
    late _RecordingIcon icon;
    late AppLocalizations l10n;
    late UnreadBadge badge;

    setUp(() {
      icon = _RecordingIcon();
      l10n = appLocalizationsFor(AppLanguage.english);
      badge = UnreadBadge(icon: icon, localizations: () => l10n);
    });

    test('shows nothing before the room list is known', () {
      badge
        ..updateRoom(_room('!a', unread: 1))
        ..forgetRoom('!a')
        ..refreshDescription();
      expect(icon.shown, isEmpty);
    });

    test('keeps the total through changes, additions and removals', () {
      badge
        ..setRooms([_room('!a', unread: 2), _room('!b', unread: 3)])
        ..updateRoom(_room('!a', unread: 4))
        ..updateRoom(_room('!c', unread: 1))
        ..updateRoom(_room('!b', mode: RoomNotificationMode.mute))
        ..forgetRoom('!a')
        ..forgetRoom('!unknown');
      expect(icon.shown.map((shown) => shown.$1), [5, 7, 8, 5, 1]);
    });

    test('a new room list replaces the total it had worked out', () {
      badge
        ..setRooms([_room('!a', unread: 2), _room('!b', unread: 3)])
        ..updateRoom(_room('!a', unread: 4))
        ..setRooms([_room('!c', unread: 1)])
        ..updateRoom(_room('!c', unread: 2));
      expect(icon.shown.map((shown) => shown.$1), [5, 7, 1, 2]);
    });

    test('restores a same total once the icon cannot be trusted', () {
      badge
        ..setRooms([_room('!a', unread: 2)])
        ..distrustIcon()
        ..setRooms([_room('!a', unread: 2)]);
      expect(icon.shown.map((shown) => shown.$1), [2, 2]);
    });

    test('leaves a distrusted icon alone until the room list is known', () {
      badge
        ..setRooms([_room('!a', unread: 2), _room('!b', unread: 3)])
        ..distrustIcon()
        ..updateRoom(_room('!a'))
        ..forgetRoom('!b')
        ..refreshDescription();
      expect(icon.shown, hasLength(1));
      expect(badge.awaitsRooms, isTrue);

      badge.setRooms([_room('!b', unread: 1)]);
      expect(icon.shown.last.$1, 1);
      expect(badge.awaitsRooms, isFalse);
    });

    test('clears at zero', () {
      badge
        ..setRooms([_room('!a', unread: 2)])
        ..updateRoom(_room('!a'));
      expect(icon.shown.map((shown) => shown.$1), [2, 0]);
    });

    test('describes the number', () {
      badge.setRooms([_room('!a', unread: 1)]);
      expect(icon.shown.last.$2, '1 unread message');
      badge.updateRoom(_room('!a', unread: 2));
      expect(icon.shown.last.$2, '2 unread messages');
    });

    test('rewords the description when the language changes, once', () {
      badge.setRooms([_room('!a', unread: 2)]);

      badge.refreshDescription();
      expect(icon.shown, hasLength(1));

      l10n = appLocalizationsFor(AppLanguage.simplifiedChinese);
      badge
        ..refreshDescription()
        ..refreshDescription();
      expect(icon.shown, hasLength(2));
      expect(icon.shown.last, (2, '2 条未读消息'));
    });
  });
}
