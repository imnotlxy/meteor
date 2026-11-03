import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/account_profile.dart';

void main() {
  test('an avatar change names exactly one kind of change', () {
    expect(const KeepAvatar().toJson(), {'kind': 'keep'});
    expect(const RemoveAvatar().toJson(), {'kind': 'remove'});
    expect(
      ReplaceAvatar(Uint8List.fromList([1]), contentType: 'image/png').toJson(),
      {'kind': 'replace', 'contentType': 'image/png'},
    );
  });
}
