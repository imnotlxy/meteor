import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_activation.dart';
import 'package:meteor/services/notification_tap_router.dart';
import 'package:meteor/services/notification_target.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/notification_activation');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<NotificationTarget> opened;
  late NotificationTapRouter taps;

  setUp(() {
    opened = [];
    taps = NotificationTapRouter()..onOpen = opened.add;
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  void runnerKeeps(Object? pending) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      return call.method == 'listen' ? pending : null;
    });
  }

  test('opens the click that started the app once its session runs', () async {
    runnerKeeps(['acc', '!room:localhost', r'$event']);

    await NotificationActivation(taps, channel: channel).listen();
    expect(opened, isEmpty);
    taps.setAuthenticated(true);
    await pumpEventQueue();

    expect(opened.single.accountId, 'acc');
    expect(opened.single.roomId, '!room:localhost');
    expect(opened.single.eventId, r'$event');
  });

  test('opens a later click in the account it names', () async {
    runnerKeeps(null);
    await NotificationActivation(taps, channel: channel).listen();
    taps.setAuthenticated(true);
    await pumpEventQueue();

    await messenger.handlePlatformMessage(
      channel.name,
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('open', ['', '!room:localhost', '']),
      ),
      (_) {},
    );

    expect(opened.single.accountId, isNull);
    expect(opened.single.roomId, '!room:localhost');
    expect(opened.single.eventId, isNull);
  });

  test('ignores what names no room', () async {
    runnerKeeps(['acc', '', r'$event']);
    await NotificationActivation(taps, channel: channel).listen();
    taps.setAuthenticated(true);
    await pumpEventQueue();

    expect(opened, isEmpty);
  });
}
