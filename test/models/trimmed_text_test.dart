import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/trimmed_text.dart';

void main() {
  test('trims surrounding whitespace and keeps inner whitespace', () {
    expect('  hello world \n'.trimmedOrNull, 'hello world');
    expect('hello'.trimmedOrNull, 'hello');
  });

  test('turns empty and whitespace-only text into null', () {
    expect(''.trimmedOrNull, isNull);
    expect(' \t\n '.trimmedOrNull, isNull);
  });
}
