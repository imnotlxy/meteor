import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/room_security.dart';

Map<String, Object?> _settings({required Object? localAliases}) => {
  'aliasServerName': 'localhost',
  'allowedSpaceIds': <Object?>[],
  'altAliases': <Object?>[],
  'canonicalAlias': null,
  'historyVisibility': 'shared',
  'isEncrypted': false,
  'isPublishedInDirectory': false,
  'joinRule': 'invite',
  'joinedSpaces': <Object?>[],
  'localAliases': localAliases,
  'permissions': {
    'canChangeHistoryVisibility': true,
    'canChangeJoinRule': true,
    'canChangeMainAddress': true,
    'canEnableEncryption': true,
  },
  'supportsRestricted': true,
};

void main() {
  test('decodes the addresses of the homeserver', () {
    final settings = RoomSecuritySettings.fromJson(
      _settings(localAliases: ['#room:localhost']),
    );

    expect(settings.localAliases, ['#room:localhost']);
  });

  test('addresses that could not be loaded are none', () {
    for (final unloaded in <Object?>[null, 'failed', <String, Object?>{}]) {
      final settings = RoomSecuritySettings.fromJson(
        _settings(localAliases: unloaded),
      );

      expect(settings.localAliases, isNull, reason: '$unloaded');
    }
  });
}
