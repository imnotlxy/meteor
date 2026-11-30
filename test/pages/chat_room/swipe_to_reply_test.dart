import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/services/linux_window_frame.dart';
import 'package:meteor/services/native/meteor_native.dart';

import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';

const _body = 'The quick brown fox jumps over the lazy dog';

/// Enough of these pass the reply threshold; a single big move would not,
/// since a drag drops the event that takes it past its slop.
const _swipeStep = Offset(-8, 0);
const _swipeSteps = 15;

/// Past the 1px slop of a horizontal drag but within the 2px of the
/// selection's pan, as the first event of a slow drag is.
const _firstSlowStep = Offset(-1.5, 0);

/// A two-finger swipe's pan on Linux, where the embedder makes it about five
/// times what other platforms report.
const _linuxPanStep = Offset(-100, 0);
const _linuxPanSteps = 20;

/// The most a message may move: one and a half thresholds, with a little
/// room for the curve's end.
const _maximumOffset = 96.0;

final _desktop = TargetPlatformVariant.only(TargetPlatform.linux);
final _phone = TargetPlatformVariant.only(TargetPlatform.android);

ChatMessage _message({String id = 'target', String body = _body}) =>
    ChatMessage(
      id: id,
      eventId: '\$$id',
      senderId: '@erin:localhost',
      senderName: 'Erin',
      body: body,
      timestamp: DateTime(2026, 1, 1, 10),
    );

/// More messages than the page has room for, with [_body] in the middle.
List<ChatMessage> _longHistory() => [
  for (var index = 0; index < 30; index++)
    _message(id: 'before$index', body: 'Earlier message $index'),
  _message(),
  for (var index = 0; index < 8; index++)
    _message(id: 'after$index', body: 'Later message $index'),
];

void main() {
  late Directory dataDir;
  // Composer drafts outlive the page, so a reply left by one test would show
  // up in the next one opening the same room.
  var openedRooms = 0;

  setUp(() async {
    MeteorNative.instanceForTesting = FakeNative(responses: chatRoomResponses);
    dataDir = await Directory.systemTemp.createTemp('meteor_swipe_test');
  });
  tearDown(() async {
    MeteorNative.instanceForTesting = null;
    LinuxWindowFrame.state.value = null;
    await dataDir.delete(recursive: true);
  });

  final messageText = find.textContaining(_body, findRichText: true).first;
  final replyBanner = find.text('Replying to Erin');

  Future<void> openRoom(
    WidgetTester tester, {
    List<ChatMessage>? messages,
  }) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: dataDir.path);
    addTearDown(settings.dispose);
    final timeline = FakeTimeline(messages: messages ?? [_message()]);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          home: ChatRoomPage(
            roomId: '!swipe${openedRooms++}:localhost',
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                timeline,
          ),
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> drag(
    WidgetTester tester,
    Offset from, {
    required PointerDeviceKind kind,
  }) async {
    final gesture = await tester.startGesture(from, kind: kind);
    await gesture.moveBy(_firstSlowStep);
    await tester.pump();
    for (var step = 0; step < _swipeSteps; step++) {
      await gesture.moveBy(_swipeStep);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Pans by [step] [steps] times with two fingers on a trackpad, then calls
  /// [whileDown] before they lift.
  Future<void> trackpadPan(
    WidgetTester tester,
    Offset at, {
    Offset step = _linuxPanStep,
    int steps = _linuxPanSteps,
    Future<void> Function(TestGesture gesture, Offset pan)? whileDown,
  }) async {
    final gesture = await tester.createGesture(
      kind: PointerDeviceKind.trackpad,
    );
    await gesture.panZoomStart(at);
    await tester.pump();
    for (var index = 1; index <= steps; index++) {
      await gesture.panZoomUpdate(at, pan: step * index.toDouble());
      await tester.pump();
    }
    await whileDown?.call(gesture, step * steps.toDouble());
    await gesture.panZoomEnd();
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
  }

  /// Replies through the message's menu, which quotes what is selected.
  Future<String> quoteOfMenuReply(WidgetTester tester) async {
    await tester.tap(
      messageText,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Reply'));
    await tester.pump(const Duration(seconds: 1));
    expect(replyBanner, findsOneWidget);
    return tester.widget<TextField>(find.byType(TextField)).controller!.text;
  }

  testWidgets('dragging the mouse over message text selects it', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getCenter(messageText),
      kind: PointerDeviceKind.mouse,
    );

    expect(replyBanner, findsNothing);
    final quote = (await quoteOfMenuReply(tester)).trim();
    expect(quote, isNotEmpty);
    expect(_body, contains(quote));
  }, variant: _desktop);

  testWidgets('dragging the mouse beside message text does not reply', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getTopRight(messageText) + const Offset(40, 0),
      kind: PointerDeviceKind.mouse,
    );

    expect(replyBanner, findsNothing);
  }, variant: _desktop);

  testWidgets('swiping a finger over a message replies on a phone', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getCenter(messageText),
      kind: PointerDeviceKind.touch,
    );

    expect(replyBanner, findsOneWidget);
  }, variant: _phone);

  testWidgets('swiping a finger beside message text replies on a desktop', (
    tester,
  ) async {
    await openRoom(tester);

    await drag(
      tester,
      tester.getTopRight(messageText) + const Offset(40, 0),
      kind: PointerDeviceKind.touch,
    );

    expect(replyBanner, findsOneWidget);
  }, variant: _desktop);

  testWidgets('swiping two fingers on a trackpad replies without selecting', (
    tester,
  ) async {
    await openRoom(tester);

    await trackpadPan(tester, tester.getCenter(messageText));

    expect(replyBanner, findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
  }, variant: _desktop);

  testWidgets('a trackpad swipe short of the threshold springs back', (
    tester,
  ) async {
    await openRoom(tester);
    final restingLeft = tester.getTopLeft(messageText).dx;
    late double leftWhileDown;

    await trackpadPan(
      tester,
      tester.getCenter(messageText),
      steps: 4,
      whileDown: (_, _) async {
        leftWhileDown = tester.getTopLeft(messageText).dx;
      },
    );

    expect(leftWhileDown, lessThan(restingLeft));
    expect(replyBanner, findsNothing);
    expect(tester.getTopLeft(messageText).dx, restingLeft);
  }, variant: _desktop);

  testWidgets('coming back below the threshold before letting go cancels', (
    tester,
  ) async {
    await openRoom(tester);

    await trackpadPan(
      tester,
      tester.getCenter(messageText),
      whileDown: (gesture, pan) async {
        await gesture.panZoomUpdate(Offset.zero, pan: pan * 0.4);
        await tester.pump();
      },
    );

    expect(replyBanner, findsNothing);
  }, variant: _desktop);

  testWidgets('a mostly vertical trackpad scroll only scrolls the timeline', (
    tester,
  ) async {
    await openRoom(tester, messages: _longHistory());
    final before = tester.getTopLeft(messageText);

    await trackpadPan(
      tester,
      tester.getCenter(messageText),
      step: const Offset(-40, 60),
    );

    final after = tester.getTopLeft(
      find.textContaining(_body, findRichText: true).first,
    );
    expect(replyBanner, findsNothing);
    expect(after.dx, before.dx);
    expect(after.dy, greaterThan(before.dy));
  }, variant: _desktop);

  testWidgets('a horizontal trackpad swipe keeps the timeline from scrolling', (
    tester,
  ) async {
    await openRoom(tester, messages: _longHistory());
    final restingTop = tester.getTopLeft(messageText).dy;
    late double topWhileDown;

    await trackpadPan(
      tester,
      tester.getCenter(messageText),
      whileDown: (gesture, pan) async {
        await gesture.panZoomUpdate(
          Offset.zero,
          pan: pan + const Offset(0, 400),
        );
        await tester.pump();
        topWhileDown = tester.getTopLeft(messageText).dy;
      },
    );

    expect(topWhileDown, restingTop);
    expect(replyBanner, findsOneWidget);
  }, variant: _desktop);

  testWidgets('a horizontal wheel neither moves a message nor replies', (
    tester,
  ) async {
    await openRoom(tester);
    final restingLeft = tester.getTopLeft(messageText).dx;
    final mouse = TestPointer(1, PointerDeviceKind.mouse);
    final at = tester.getCenter(messageText);
    await tester.sendEventToBinding(mouse.hover(at));

    for (var notch = 0; notch < 20; notch++) {
      await tester.sendEventToBinding(mouse.scroll(const Offset(53, 0)));
      await tester.pump();
      expect(tester.getTopLeft(messageText).dx, restingLeft);
    }
    await tester.pump(const Duration(seconds: 1));

    expect(replyBanner, findsNothing);
  }, variant: _desktop);

  for (final (setting, fingers, pan, replies) in const [
    ('natural', 'left', _linuxPanStep, true),
    ('natural', 'right', Offset(100, 0), false),
    ('traditional', 'right', _linuxPanStep, true),
    ('traditional', 'left', Offset(100, 0), false),
  ]) {
    testWidgets('with $setting scrolling, fingers going $fingers '
        '${replies ? 'take the message along and reply' : 'do nothing'}', (
      tester,
    ) async {
      await openRoom(tester);
      final restingLeft = tester.getTopLeft(messageText).dx;
      late double leftWhileDown;

      await trackpadPan(
        tester,
        tester.getCenter(messageText),
        step: pan,
        whileDown: (_, _) async {
          leftWhileDown = tester.getTopLeft(messageText).dx;
        },
      );

      expect(
        leftWhileDown,
        replies ? lessThan(restingLeft) : equals(restingLeft),
      );
      expect(replyBanner, replies ? findsOneWidget : findsNothing);
    }, variant: _desktop);
  }

  for (final (platform, step, stepsShort) in const [
    (TargetPlatform.macOS, Offset(-50, 0), 5),
    (TargetPlatform.windows, Offset(-50, 0), 5),
    (TargetPlatform.linux, _linuxPanStep, 6),
  ]) {
    testWidgets('a trackpad swipe travels as far as in Telegram Desktop', (
      tester,
    ) async {
      await openRoom(tester);
      final at = tester.getCenter(messageText);

      await trackpadPan(tester, at, step: step, steps: stepsShort);
      expect(replyBanner, findsNothing);

      await trackpadPan(tester, at, step: step, steps: stepsShort + 2);
      expect(replyBanner, findsOneWidget);
    }, variant: TargetPlatformVariant.only(platform));
  }

  testWidgets('on X11 a trackpad pan is left to scrolling', (tester) async {
    LinuxWindowFrame.state.value = const LinuxWindowFrameState(
      useSystemTitleBar: false,
      isHeaderBarActive: false,
      isX11: true,
    );
    await openRoom(tester, messages: _longHistory());
    final before = tester.getTopLeft(messageText);
    late Offset whileDown;

    await trackpadPan(
      tester,
      tester.getCenter(messageText),
      whileDown: (gesture, pan) async {
        whileDown = tester.getTopLeft(messageText);
        await gesture.panZoomUpdate(
          Offset.zero,
          pan: pan + const Offset(0, 300),
        );
        await tester.pump();
      },
    );

    expect(whileDown.dx, before.dx);
    expect(replyBanner, findsNothing);
    expect(
      tester
          .getTopLeft(find.textContaining(_body, findRichText: true).first)
          .dy,
      greaterThan(before.dy),
    );
  }, variant: _desktop);

  testWidgets('a message tightens past the threshold and stops at its limit', (
    tester,
  ) async {
    await openRoom(tester);
    final restingLeft = tester.getTopLeft(messageText).dx;
    final at = tester.getCenter(messageText);
    final gesture = await tester.startGesture(
      at,
      kind: PointerDeviceKind.touch,
    );
    await gesture.moveBy(const Offset(-20, 0));
    await tester.pump();

    double offset() => restingLeft - tester.getTopLeft(messageText).dx;
    await gesture.moveBy(const Offset(-60, 0));
    await tester.pump();
    final nearThreshold = offset();
    await gesture.moveBy(const Offset(-20, 0));
    await tester.pump();
    final pastThreshold = offset();
    await gesture.moveBy(const Offset(-500, 0));
    await tester.pump();
    final atLimit = offset();
    await gesture.up();
    await tester.pump(const Duration(seconds: 1));

    expect(pastThreshold - nearThreshold, lessThan(20));
    expect(pastThreshold, greaterThan(nearThreshold));
    expect(atLimit, greaterThan(pastThreshold));
    expect(atLimit, lessThanOrEqualTo(_maximumOffset));
    expect(replyBanner, findsOneWidget);
  }, variant: _phone);

  testWidgets('reaching the threshold again gives the feedback again', (
    tester,
  ) async {
    final haptics = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'HapticFeedback.vibrate') {
          haptics.add(call.arguments as String);
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await openRoom(tester);
    final gesture = await tester.startGesture(
      tester.getCenter(messageText),
      kind: PointerDeviceKind.touch,
    );
    await gesture.moveBy(const Offset(-30, 0));
    await tester.pump();

    await gesture.moveBy(const Offset(-70, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-5, 0));
    await tester.pump();
    expect(haptics, hasLength(1));

    await gesture.moveBy(const Offset(45, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(-45, 0));
    await tester.pump();
    expect(haptics, hasLength(2));

    await gesture.up();
    await tester.pump(const Duration(seconds: 1));
  }, variant: _phone);
}
