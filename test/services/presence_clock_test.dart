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

  testWidgets('PresenceClock stops when its last listener leaves during a '
      'tick', (tester) async {
    final clock = PresenceClock.instance;
    void leaveOnTick() => clock.removeListener(leaveOnTick);
    clock.addListener(leaveOnTick);
    await tester.pump(const Duration(minutes: 1));

    await tester.pump(const Duration(seconds: 30));
    var ticks = 0;
    void onTick() => ticks++;
    clock.addListener(onTick);
    await tester.pump(const Duration(seconds: 30));
    expect(ticks, 0, reason: 'a new listener starts a fresh minute');
    await tester.pump(const Duration(seconds: 30));
    expect(ticks, 1);

    clock.removeListener(onTick);
  });

  testWidgets('PresenceClock keeps ticking when a listener that already left '
      'is removed again', (tester) async {
    final clock = PresenceClock.instance;
    var ticks = 0;
    void onTick() => ticks++;
    void gone() {}
    clock.addListener(gone);
    clock.addListener(onTick);
    clock.removeListener(gone);
    clock.removeListener(gone);

    await tester.pump(const Duration(minutes: 1));
    expect(ticks, 1);

    clock.removeListener(onTick);
  });
}
