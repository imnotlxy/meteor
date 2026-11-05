import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/sync_state.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/sync_indicator.dart';

const _idle = SyncStatus(state: SyncState.idle);
const _connecting = SyncStatus(state: SyncState.connecting);
const _updating = SyncStatus(state: SyncState.updating);

void main() {
  late SyncIndicatorDebouncer debouncer;

  setUp(() => debouncer = SyncIndicatorDebouncer());
  tearDown(() => debouncer.dispose());

  testWidgets('a brief blip never leaves "Chats"', (tester) async {
    final shown = <SyncIndicator>[];
    debouncer.addListener(() => shown.add(debouncer.indicator));

    debouncer.add(_connecting);
    await tester.pump(const Duration(milliseconds: 800));
    debouncer.add(_updating);
    await tester.pump(const Duration(milliseconds: 300));
    debouncer.add(_idle);
    await tester.pump(const Duration(seconds: 5));

    expect(debouncer.indicator, SyncIndicator.chats);
    expect(shown, everyElement(SyncIndicator.chats));
  });

  testWidgets('a lasting outage shows the latest state after the grace '
      'period', (tester) async {
    debouncer.add(_connecting);
    await tester.pump(const Duration(milliseconds: 700));
    debouncer.add(_updating);
    await tester.pump(const Duration(milliseconds: 499));
    expect(debouncer.indicator, SyncIndicator.chats);

    await tester.pump(const Duration(milliseconds: 1));
    expect(debouncer.indicator, SyncIndicator.updating);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a shown indicator is held for the minimum display time', (
    tester,
  ) async {
    debouncer.add(_connecting);
    await tester.pump(const Duration(milliseconds: 1200));
    expect(debouncer.indicator, SyncIndicator.connecting);

    debouncer.add(_updating);
    await tester.pump(const Duration(milliseconds: 100));
    debouncer.add(_idle);
    await tester.pump(const Duration(milliseconds: 800));
    expect(debouncer.indicator, SyncIndicator.connecting);

    await tester.pump(const Duration(milliseconds: 100));
    expect(debouncer.indicator, SyncIndicator.chats);
  });

  testWidgets('flapping between states changes the label at most once per '
      'hold', (tester) async {
    debouncer.add(_connecting);
    await tester.pump(const Duration(milliseconds: 1200));

    final shown = <SyncIndicator>[];
    debouncer.addListener(() => shown.add(debouncer.indicator));
    for (var i = 0; i < 10; i++) {
      debouncer.add(i.isEven ? _updating : _connecting);
      await tester.pump(const Duration(milliseconds: 200));
    }

    expect(shown.length, lessThanOrEqualTo(2));
    await tester.pump(const Duration(seconds: 2));
    expect(debouncer.indicator, SyncIndicator.connecting);
  });

  testWidgets('new error details for the shown state apply immediately', (
    tester,
  ) async {
    debouncer.add(_connecting);
    await tester.pump(const Duration(milliseconds: 1200));

    debouncer.add(
      const SyncStatus(
        state: SyncState.connecting,
        errorCode: HubErrorCode.timeout,
      ),
    );

    expect(debouncer.value.errorCode, HubErrorCode.timeout);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('persistent errors show without a grace period', (tester) async {
    debouncer.add(
      const SyncStatus(
        state: SyncState.connecting,
        errorCode: HubErrorCode.unsupported,
        persistent: true,
      ),
    );

    expect(debouncer.indicator, SyncIndicator.notSyncing);
    await tester.pump(const Duration(seconds: 2));
  });
}
