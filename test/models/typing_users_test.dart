import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/typing_users.dart';

void main() {
  test('decodes the typing users of a room', () {
    final typing = TypingUsers.fromJson({
      'roomId': '!room:localhost',
      'users': [
        {'userId': '@alice:localhost', 'displayName': 'Alice'},
        {'userId': '@bob:localhost', 'displayName': 'bob'},
      ],
    });

    expect(typing.roomId, '!room:localhost');
    expect(typing.users.map((user) => user.userId), [
      '@alice:localhost',
      '@bob:localhost',
    ]);
    expect(typing.displayNames, ['Alice', 'bob']);
  });
}
