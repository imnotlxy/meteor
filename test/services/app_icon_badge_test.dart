import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/app_icon_badge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('cc.lxy.meteor/taskbar_badge');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<Map<Object?, Object?>> sent(int count) async {
    late MethodCall received;
    messenger.setMockMethodCallHandler(channel, (call) async {
      received = call;
      return null;
    });
    await const WindowsTaskbarBadge().show(count, description: 'unread');
    expect(received.method, 'show');
    return received.arguments as Map<Object?, Object?>;
  }

  test('labels the overlay with the count up to 99', () async {
    expect((await sent(1))['label'], '1');
    expect((await sent(99))['label'], '99');
  });

  test('labels larger counts 99+', () async {
    expect((await sent(100))['label'], '99+');
  });

  test('an empty label takes the overlay away', () async {
    expect((await sent(0))['label'], '');
  });

  test('passes the description on', () async {
    expect((await sent(3))['description'], 'unread');
  });

  test('a runner without the channel is no error', () async {
    await const WindowsTaskbarBadge().show(1, description: 'unread');
  });
}
