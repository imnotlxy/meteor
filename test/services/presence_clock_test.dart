import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/presence_store.dart';

void main() {
  testWidgets('PresenceClock ticks every minute only while listened to', (
    tester,
  ) async {
    var ticks = 0;
    void onTick() => ticks++;

    PresenceClock.instance.addListener(onTick);
    await tester.pump(const Duration(seconds: 59));
    expect(ticks, 0);
    await tester.pump(const Duration(seconds: 1));
    expect(ticks, 1);
    await tester.pump(const Duration(minutes: 2));
    expect(ticks, 3);

    PresenceClock.instance.removeListener(onTick);
    await tester.pump(const Duration(minutes: 5));
    expect(ticks, 3);
  });
}
