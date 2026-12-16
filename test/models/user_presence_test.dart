import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/user_presence.dart';

void main() {
  final now = DateTime(2026, 10, 28, 12);
  final l10n = lookupAppLocalizations(const Locale('en'));

  group('UserPresence.fromJson', () {
    test('decodes every field', () {
      final presence = UserPresence.fromJson({
        'userId': '@bob:localhost',
        'presence': 'online',
        'lastActiveMillis': now.millisecondsSinceEpoch,
        'currentlyActive': true,
        'statusMsg': 'Working on Meteor',
      });

      expect(presence.userId, '@bob:localhost');
      expect(presence.state, PresenceState.online);
      expect(presence.lastActive, now);
      expect(presence.currentlyActive, isTrue);
      expect(presence.statusMessage, 'Working on Meteor');
    });

    test('decodes unknown presence without a time or message', () {
      final presence = UserPresence.fromJson({
        'userId': '@dave:localhost',
        'presence': 'unknown',
        'lastActiveMillis': null,
        'currentlyActive': false,
        'statusMsg': null,
      });

      expect(
        presence,
        const UserPresence(
          userId: '@dave:localhost',
          state: PresenceState.unknown,
        ),
      );
      expect(presence.isKnown, isFalse);
    });
  });

  group('UserPresence labels', () {
    test('describe online and idle users', () {
      const online = UserPresence(
        userId: '@bob:localhost',
        state: PresenceState.online,
        statusMessage: 'Working on Meteor',
      );
      const idle = UserPresence(
        userId: '@carol:localhost',
        state: PresenceState.unavailable,
      );

      expect(online.stateLabel(l10n, now), 'Online');
      expect(online.summary(l10n, now), 'Online · Working on Meteor');
      expect(idle.summary(l10n, now), 'Idle');
    });

    test('describe offline users by when they were last active', () {
      final lastSeen = UserPresence(
        userId: '@dave:localhost',
        state: PresenceState.offline,
        lastActive: now.subtract(const Duration(minutes: 5)),
      );
      const offline = UserPresence(
        userId: '@dave:localhost',
        state: PresenceState.offline,
      );

      expect(lastSeen.stateLabel(l10n, now), 'Last seen 5 min ago');
      expect(offline.stateLabel(l10n, now), 'Offline');
    });

    test('show nothing for unknown presence', () {
      const unknown = UserPresence(
        userId: '@eve:localhost',
        state: PresenceState.unknown,
      );

      expect(unknown.stateLabel(l10n, now), isNull);
      expect(unknown.summary(l10n, now), isNull);
    });
  });

  group('lastSeenLabel', () {
    String label(Duration ago) => lastSeenLabel(l10n, now.subtract(ago), now);

    test('uses coarse units', () {
      expect(label(const Duration(seconds: 59)), 'Last seen just now');
      expect(label(const Duration(minutes: 1)), 'Last seen 1 min ago');
      expect(label(const Duration(minutes: 59)), 'Last seen 59 min ago');
      expect(label(const Duration(hours: 1)), 'Last seen 1 h ago');
      expect(label(const Duration(hours: 23)), 'Last seen 23 h ago');
      expect(label(const Duration(days: 1)), 'Last seen yesterday');
      expect(label(const Duration(days: 6)), 'Last seen 6 days ago');
      expect(label(const Duration(days: 45)), 'Last seen over a month ago');
    });

    test('is localized', () {
      final zh = lookupAppLocalizations(
        const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
      );
      expect(
        lastSeenLabel(zh, now.subtract(const Duration(minutes: 5)), now),
        '5 分钟前在线',
      );
    });

    test('treats a clock slightly behind the server as just now', () {
      expect(label(const Duration(seconds: -20)), 'Last seen just now');
    });
  });
}
