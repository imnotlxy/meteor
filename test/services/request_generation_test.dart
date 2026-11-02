import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/request_generation.dart';

void main() {
  test('only the latest request is current', () {
    final requests = RequestGeneration();
    final first = requests.begin();
    expect(first.isCurrent, isTrue);

    final second = requests.begin();
    expect(first.isCurrent, isFalse);
    expect(second.isCurrent, isTrue);
  });

  test('invalidating makes requests in flight stale', () {
    final requests = RequestGeneration();
    final ticket = requests.begin();
    requests.invalidate();
    expect(ticket.isCurrent, isFalse);
    expect(requests.begin().isCurrent, isTrue);
  });
}
