import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/native/meteor_native.dart';

void main() {
  test('request ids of a newer port generation never reuse older ones', () {
    const commandsPerIsolate = 1000000;
    final previous = MeteorNative.firstRequestId(1);
    final current = MeteorNative.firstRequestId(2);
    expect(current, greaterThan(previous + commandsPerIsolate));
  });

  test('request ids stay positive so they survive the signed wire format', () {
    expect(MeteorNative.firstRequestId(0x7fffffff), greaterThan(0));
  });
}
