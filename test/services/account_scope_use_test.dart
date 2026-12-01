import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Pages and widgets ask and follow the account of the session they are
/// shown in, through its `AccountScope`. The facades `Hub` and `HubEvents`
/// resolve the account in front when they are used, which after a switch is
/// another one, so they are left to what belongs to no session: the app's
/// own commands and events, and the files listed here.
void main() {
  /// What uses an account through a facade, and why: the file, the facade
  /// and the one member it may use there. Anything else in the same file
  /// goes through the scope like everywhere.
  const exceptions = {
    // Avatars and emoticons also show without a session, as in the share
    // extension, and are kept in the app-wide cache of image bytes.
    ('lib/widgets/avatar.dart', 'Hub', 'accountAvatar'),
    ('lib/widgets/avatar.dart', 'Hub', 'roomAvatar'),
    ('lib/widgets/mxc_image.dart', 'Hub', 'mxcImage'),
    // One player for the app, which plays on whatever page shows.
    (
      'lib/pages/chat_room/audio/message_audio_repository.dart',
      'Hub',
      'mediaFile',
    ),
  };

  test('pages and widgets reach an account only through its scope', () {
    final ofTheApp = {
      ..._membersOf(
        'lib/services/native/generated/app.g.dart',
        'AppCommandsOfRust',
      ),
      ..._membersOf(
        'lib/services/native/generated/events.g.dart',
        'AppEventsOfRust',
      ),
      // Written by hand in `hub.dart`, about the app's accounts.
      'listAccounts', 'accountSwitching', 'accountUnread',
    };
    expect(ofTheApp, containsAll(['login', 'switchAccount', 'loggedOut']));

    final found = <String>[];
    final used = <(String, String, String?)>{};
    for (final directory in ['lib/pages', 'lib/widgets']) {
      for (final file in Directory(directory).listSync(recursive: true)) {
        if (file is! File || !file.path.endsWith('.dart')) continue;
        final path = file.path.replaceAll(r'\', '/');
        final lines = file.readAsLinesSync();
        for (var index = 0; index < lines.length; index++) {
          for (final use in _facadeUses(lines[index])) {
            if (ofTheApp.contains(use.member)) continue;
            final exception = (path, use.facade, use.member);
            if (exceptions.contains(exception)) {
              used.add(exception);
              continue;
            }
            found.add('$path:${index + 1}: ${use.text}');
          }
        }
      }
    }

    expect(
      found,
      isEmpty,
      reason:
          'Take the account from AccountScope (context.account, or the '
          'AccountScoped mixin of a State) rather than from Hub or HubEvents.',
    );
    expect(used, exceptions, reason: 'An exception that is no longer one');
  });

  test('an exception lets one member of one facade through, in one file', () {
    final uses = _facadeUses(
      'Hub.accountAvatar(u) ?? Hub.roomMembers(r); HubEvents.accountAvatar;',
    ).toList();

    expect(
      [for (final use in uses) (use.facade, use.member)],
      [
        ('Hub', 'accountAvatar'),
        ('Hub', 'roomMembers'),
        ('HubEvents', 'accountAvatar'),
      ],
    );
  });

  test('a use of a facade is found however it is written', () {
    List<String?> members(String line) => [
      for (final use in _facadeUses(line)) use.member,
    ];

    expect(members('await Hub.roomMembers(id);'), ['roomMembers']);
    expect(members('HubEvents.syncState.listen(f);'), ['syncState']);
    expect(members('load: load ?? Hub.previewRoom,'), ['previewRoom']);
    expect(members('final hub = account ?? Hub;'), [null]);
    expect(members('Hub\n'), [null]);
    expect(members('  /// See [Hub.mxcImage].'), isEmpty);
    expect(members('final x = y; // Hub.login'), isEmpty);
    expect(members('AccountHub.new, ForegroundHub, hub.login()'), isEmpty);
    expect(members("Text('Hub.login')"), isEmpty);
  });
}

/// The methods and getters [mixin] of the generated [path] declares.
Set<String> _membersOf(String path, String mixin) {
  final source = File(path).readAsStringSync();
  final start = source.indexOf('mixin $mixin ');
  expect(start, isNot(-1), reason: '$mixin is not in $path');
  final end = source.indexOf('\nbase mixin ', start + 1);
  final body = source.substring(start, end == -1 ? source.length : end);
  return {
    for (final match in RegExp(
      r'^  (?:Future|Stream)<.*?>\s+(?:get\s+)?(\w+)\s*(?:\(|=>)',
      multiLine: true,
      dotAll: true,
    ).allMatches(body))
      match.group(1)!,
  };
}

final _facade = RegExp(r"(?<![\w.$'])(Hub(?:Events)?)\b(?:\s*\.\s*(\w+))?");

/// Where the code of [line], not its comments or strings, names a facade.
Iterable<({String facade, String? member, String text})> _facadeUses(
  String line,
) sync* {
  final comment = line.indexOf('//');
  final code = (comment == -1 ? line : line.substring(0, comment)).replaceAll(
    RegExp(
      r"'[^']*'"
      r'|"[^"]*"',
    ),
    "''",
  );
  for (final match in _facade.allMatches(code)) {
    yield (
      facade: match.group(1)!,
      member: match.group(2),
      text: match.group(0)!,
    );
  }
}
