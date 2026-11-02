import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/pages/room_list/selected_room_key.dart';

void main() {
  test('keeps one key, for the selected room only', () {
    final selected = SelectedRoomKey();

    final first = selected.keyFor('!a:localhost');
    expect(selected.keyFor('!a:localhost'), same(first));
    expect(selected.keyOf('!a:localhost'), same(first));

    for (var index = 0; index < 100; index++) {
      selected.keyFor('!room$index:localhost');
    }

    expect(selected.keyOf('!a:localhost'), isNull);
    expect(selected.keyOf('!room98:localhost'), isNull);
    expect(selected.keyOf('!room99:localhost'), isNotNull);
    expect(selected.keyFor('!a:localhost'), isNot(same(first)));
  });
}
