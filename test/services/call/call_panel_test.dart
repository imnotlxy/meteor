import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show Brightness, ColorScheme;
import 'package:meteor/services/call/call_notifications.dart';
import 'package:meteor/services/call/call_panel.dart';
import 'package:meteor/widgets/avatar.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('test/call_panel');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;
  late RunnerCallPanel panel;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    panel = RunnerCallPanel(channel: channel);
  });

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  final colors = ColorScheme.fromSeed(
    seedColor: const Color(0xFF6750A4),
    brightness: Brightness.dark,
  );
  final avatar = Uint8List.fromList([1, 2, 3]);

  CallPanelContent content() => CallPanelContent(
    call: (accountId: '@me:x', roomId: '!room:x', callId: r'$ring'),
    title: 'Bob',
    subtitle: '语音来电 · Team 中的通话',
    initial: 'B',
    avatar: avatar,
    answer: '接听',
    decline: '拒绝',
    colors: colors,
  );

  test(
    'the runner is given the words, the picture and the theme\'s colors',
    () async {
      await panel.show(content());

      final call = calls.single;
      expect(call.method, 'show');
      final arguments = call.arguments as Map;
      expect(arguments['accountId'], '@me:x');
      expect(arguments['roomId'], '!room:x');
      expect(arguments['callId'], r'$ring');
      expect(arguments['title'], 'Bob');
      expect(arguments['subtitle'], '语音来电 · Team 中的通话');
      expect(arguments['initial'], 'B');
      expect(arguments['avatar'], avatar);
      expect(arguments['answer'], '接听');
      expect(arguments['decline'], '拒绝');
      expect(arguments['dark'], isTrue);
      final (avatarBackground, avatarForeground) = avatarFallbackTones(
        colors,
        'Bob',
      );
      expect(arguments['colors'], {
        'background': colors.surfaceContainerHigh.toARGB32(),
        'outline': colors.outlineVariant.toARGB32(),
        'title': colors.onSurface.toARGB32(),
        'subtitle': colors.onSurfaceVariant.toARGB32(),
        'avatarBackground': avatarBackground.toARGB32(),
        'avatarForeground': avatarForeground.toARGB32(),
        'answerBackground': colors.primary.toARGB32(),
        'answerForeground': colors.onPrimary.toARGB32(),
        'declineBackground': colors.error.toARGB32(),
        'declineForeground': colors.onError.toARGB32(),
      });
    },
  );

  test('a light theme makes a light panel', () async {
    await panel.show(
      CallPanelContent(
        call: content().call,
        title: 'Bob',
        subtitle: '',
        initial: 'B',
        avatar: null,
        answer: '',
        decline: '',
        colors: ColorScheme.fromSeed(seedColor: const Color(0xFF6750A4)),
      ),
    );

    expect((calls.single.arguments as Map)['dark'], isFalse);
  });

  test('closing asks the runner to close it', () async {
    await panel.close();

    expect(calls.single.method, 'close');
  });

  test('a runner that cannot show it does not throw', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => throw PlatformException(code: 'no_screen'),
    );

    await panel.show(content());
    await panel.close();
  });

  Future<void> press(String method, Map<String, Object?> arguments) async {
    final data = const StandardMethodCodec().encodeMethodCall(
      MethodCall(method, arguments),
    );
    await messenger.handlePlatformMessage(channel.name, data, (_) {});
  }

  test('its buttons reach the handlers with the call they show', () async {
    final pressed = <String>[];
    panel.callHandlers = CallNotificationHandlers(
      onOpened: (call, token) => pressed.add('open $call'),
      onAnswered: (call, token) => pressed.add('answer $call $token'),
      onDeclined: (call) => pressed.add('decline $call'),
    );
    final call = {
      'accountId': '@me:x',
      'roomId': '!room:x',
      'callId': r'$ring',
    };

    await press('answer', call);
    await press('decline', call);
    await press('answer', {...call, 'accountId': null});

    expect(pressed, [
      r'answer (accountId: @me:x, callId: $ring, roomId: !room:x) null',
      r'decline (accountId: @me:x, callId: $ring, roomId: !room:x)',
      r'answer (accountId: null, callId: $ring, roomId: !room:x) null',
    ]);
  });
}
