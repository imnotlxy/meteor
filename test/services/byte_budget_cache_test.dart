import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/byte_budget_cache.dart';

void main() {
  ByteBudgetCache<int> cacheOf({
    int maxBytes = 10,
    bool Function(String key)? isRetained,
  }) => ByteBudgetCache<int>(
    maxBytes: maxBytes,
    sizeOf: (size) => size,
    isRetained: isRetained ?? (_) => false,
  );

  test('evicts the least recently used entries once over budget', () {
    final cache = cacheOf()
      ..put('a', 4)
      ..put('b', 4);
    cache.get('a');
    cache.put('c', 4);

    expect(cache.containsKey('a'), isTrue);
    expect(cache.containsKey('b'), isFalse);
    expect(cache.containsKey('c'), isTrue);
    expect(cache.totalBytes, 8);
  });

  test('replacing an entry accounts for the size difference', () {
    final cache = cacheOf()
      ..put('a', 4)
      ..put('a', 9);

    expect(cache.totalBytes, 9);
    expect(cache.length, 1);
  });

  test('retained entries and the newest one survive eviction', () {
    final cache = cacheOf(isRetained: (key) => key == 'shown')
      ..put('shown', 8)
      ..put('old', 2)
      ..put('large', 12);

    expect(cache.containsKey('shown'), isTrue);
    expect(cache.containsKey('old'), isFalse);
    expect(cache.containsKey('large'), isTrue);
    expect(cache.totalBytes, 20);
  });

  test('trimming after a release evicts what retention kept', () {
    final retained = {'a', 'b'};
    final cache = cacheOf(isRetained: retained.contains)
      ..put('a', 8)
      ..put('b', 8);
    expect(cache.totalBytes, 16);

    retained.clear();
    cache.trim();

    expect(cache.containsKey('a'), isFalse);
    expect(cache.containsKey('b'), isTrue);
    expect(cache.totalBytes, 8);
  });
}
