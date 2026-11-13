import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/widgets/motion_animated_size.dart';
import 'package:meteor/widgets/motion_presence.dart';
import 'package:meteor/widgets/motion_switcher.dart';

import '../../support/animation_controller_watch.dart';
import '../../support/fake_native.dart';
import '../../support/fake_timeline.dart';
import '../../support/test_settings.dart';

const _roomId = '!composer-motion:localhost';
const _recorderChannel = MethodChannel('com.llfbandit.record/messages');

final _composer = find.byType(TextField);
final _sendButton = find.byTooltip('Send message');

/// Its tooltip is left out of the semantics, where [CommonFinders.byTooltip]
/// looks.
final _recordButton = find.byWidgetPredicate(
  (widget) => widget is Tooltip && widget.message == 'Record a voice message',
);

/// The switcher between the send and the record button, not the one inside
/// the send button that fades its fill.
final _actionSwitcher = find.byWidgetPredicate(
  (widget) => widget is MotionSwitcher && widget.hiddenScale < 1,
);

T _actionTransition<T extends Widget>(WidgetTester tester, Finder button) =>
    tester.widget<T>(
      find
          .ancestor(
            of: button,
            matching: find.descendant(
              of: _actionSwitcher,
              matching: find.byType(T),
            ),
          )
          .last,
    );

double _actionOpacity(WidgetTester tester, Finder button) =>
    _actionTransition<FadeTransition>(tester, button).opacity.value;

double _actionScale(WidgetTester tester, Finder button) =>
    _actionTransition<ScaleTransition>(tester, button).scale.value;

bool _actionRests(WidgetTester tester, Finder button) =>
    identical(
      _actionTransition<FadeTransition>(tester, button).opacity,
      kAlwaysCompleteAnimation,
    ) &&
    identical(
      _actionTransition<ScaleTransition>(tester, button).scale,
      kAlwaysCompleteAnimation,
    );

final _suggestions = find.ancestor(
  of: find.text('/me'),
  matching: find.byType(MotionPresence),
);

/// The room the suggestions take: the size that follows them.
double _suggestionRoom(WidgetTester tester) => tester
    .getSize(
      find.ancestor(
        of: _suggestions,
        matching: find.byType(MotionAnimatedSize),
      ),
    )
    .height;

double _suggestionOpacity(WidgetTester tester) => tester
    .widget<FadeTransition>(
      find
          .descendant(of: _suggestions, matching: find.byType(FadeTransition))
          .first,
    )
    .opacity
    .value;

double _suggestionRise(WidgetTester tester) => tester
    .widget<Transform>(
      find.descendant(of: _suggestions, matching: find.byType(Transform)).first,
    )
    .transform
    .getTranslation()
    .y;

void main() {
  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, (call) async => null);
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(_recorderChannel, null);
    MeteorNative.instanceForTesting = null;
    ComposerDraftRegistry.instance.clear();
    clearTimelineCaches();
  });

  Future<FakeNative> openRoom(
    WidgetTester tester, {
    bool reducedMotion = false,
  }) async {
    final native = FakeNative(responses: chatRoomResponses);
    MeteorNative.instanceForTesting = native;
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = createTestSettings();
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          theme: ThemeData(platform: TargetPlatform.linux),
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(disableAnimations: reducedMotion),
            child: child!,
          ),
          home: ChatRoomPage(
            roomId: _roomId,
            roomName: 'Room',
            timelineFactory: (roomId, {threadRootEventId, focusedEventId}) =>
                FakeTimeline(
                  messages: [
                    ChatMessage(
                      id: 'id0',
                      eventId: r'$event0',
                      senderId: '@bob:localhost',
                      senderName: 'bob',
                      body: 'hello',
                      timestamp: DateTime(2026, 10, 30),
                    ),
                  ],
                ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return native;
  }

  /// Puts [value] into the composer as the input method would, with nothing
  /// else happening at the same time.
  void type(WidgetTester tester, TextEditingValue value) =>
      tester.testTextInput.updateEditingValue(value);

  TextEditingValue typed(
    String text, {
    TextRange composing = TextRange.empty,
  }) => TextEditingValue(
    text: text,
    selection: TextSelection.collapsed(offset: text.length),
    composing: composing,
  );

  group('the send and the record button', () {
    testWidgets('give way to each other over a short step as the first '
        'letter is typed and the last one taken away', (tester) async {
      await openRoom(tester);
      await tester.showKeyboard(_composer);
      expect(_recordButton, findsOneWidget);
      expect(_actionRests(tester, _recordButton), isTrue);
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      type(tester, typed('h'));
      await tester.pump();
      expect(_actionOpacity(tester, _sendButton), 0);
      expect(_actionScale(tester, _sendButton), 0.7);

      await tester.pump(Durations.short3 ~/ 4);
      final sendShown = _actionOpacity(tester, _sendButton);
      final recordShown = _actionOpacity(tester, _recordButton);
      expect(sendShown, inExclusiveRange(0.3, 1));
      expect(recordShown, inExclusiveRange(0.3, 1));
      expect(_actionScale(tester, _sendButton), inExclusiveRange(0.7, 0.95));
      expect(_actionScale(tester, _recordButton), inExclusiveRange(0.7, 0.95));
      // Both have the same place; the one coming is drawn over the other.
      expect(
        tester.getCenter(_sendButton),
        offsetMoreOrLessEquals(tester.getCenter(_recordButton), epsilon: 0.5),
      );

      await tester.pump(Durations.short3);
      expect(_recordButton, findsNothing);
      expect(_actionRests(tester, _sendButton), isTrue);
      expect(controllers.undisposedOwnMotion, isEmpty);

      type(tester, typed(''));
      await tester.pump();
      await tester.pump(Durations.short3 ~/ 4);
      expect(_actionOpacity(tester, _recordButton), inExclusiveRange(0.3, 1));
      expect(_actionOpacity(tester, _sendButton), inExclusiveRange(0.3, 1));
      await tester.pump(Durations.short3);
      expect(_sendButton, findsNothing);
      expect(_actionRests(tester, _recordButton), isTrue);
      expect(controllers.undisposedOwnMotion, isEmpty);
    });

    testWidgets('only the one that came can be pressed while they change', (
      tester,
    ) async {
      final native = await openRoom(tester);
      await tester.showKeyboard(_composer);
      type(tester, typed('hello'));
      await tester.pump();
      await tester.pump(Durations.short3 ~/ 4);

      await tester.tap(_sendButton);
      await tester.pump();

      expect(native.argsOf('send_message'), hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('keep the focus and what the input method composes', (
      tester,
    ) async {
      await openRoom(tester);
      await tester.showKeyboard(_composer);
      final field = tester.widget<TextField>(_composer);

      type(tester, typed('ni', composing: const TextRange(start: 0, end: 2)));
      await tester.pump();
      await tester.pump(Durations.short3 ~/ 2);
      expect(field.focusNode!.hasFocus, isTrue);
      expect(
        field.controller!.value.composing,
        const TextRange(start: 0, end: 2),
      );

      type(tester, typed('nih', composing: const TextRange(start: 0, end: 3)));
      await tester.pump();
      type(tester, typed('你好'));
      await tester.pump(Durations.short3);
      expect(field.focusNode!.hasFocus, isTrue);
      expect(field.controller!.text, '你好');
      expect(tester.testTextInput.isVisible, isTrue);
      expect(_sendButton, findsOneWidget);
    });

    testWidgets('change places at once under reduced motion', (tester) async {
      await openRoom(tester, reducedMotion: true);
      await tester.showKeyboard(_composer);
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      type(tester, typed('h'));
      await tester.pump();
      expect(_recordButton, findsNothing);
      expect(_actionRests(tester, _sendButton), isTrue);

      type(tester, typed(''));
      await tester.pump();
      expect(_sendButton, findsNothing);
      expect(_actionRests(tester, _recordButton), isTrue);
      expect(controllers.ownMotion, isEmpty);
    });
  });

  group('the suggestions', () {
    testWidgets('rise into place and fade in while their room opens, in the '
        'shortest steps', (tester) async {
      await openRoom(tester);
      await tester.showKeyboard(_composer);

      type(tester, typed('/'));
      await tester.pump();
      expect(_suggestionOpacity(tester), 0);
      expect(_suggestionRise(tester), 8);
      expect(_suggestionRoom(tester), 0);

      await tester.pump(Durations.short2 ~/ 2);
      final opacity = _suggestionOpacity(tester);
      expect(opacity, inExclusiveRange(0.3, 1));
      expect(_suggestionRise(tester), closeTo(8 * (1 - opacity), 1e-9));
      expect(_suggestionRise(tester), greaterThan(0.5));
      final opening = _suggestionRoom(tester);
      expect(opening, greaterThan(0));

      await tester.pump(Durations.short2 ~/ 2);
      final open = _suggestionRoom(tester);
      expect(open, greaterThan(opening));
      await tester.pump(Durations.short3);
      expect(_suggestionRoom(tester), open, reason: 'its room is open first');
      expect(_suggestionOpacity(tester), 1);
      expect(_suggestionRise(tester), 0);
    });

    testWidgets('take the room of what is left in the shortest step as the '
        'typing narrows them', (tester) async {
      await openRoom(tester);
      await tester.showKeyboard(_composer);
      type(tester, typed('/'));
      await tester.pumpAndSettle();
      final all = _suggestionRoom(tester);

      type(tester, typed('/m'));
      await tester.pump();
      await tester.pump(Durations.short2 ~/ 2);
      final narrowing = _suggestionRoom(tester);
      expect(narrowing, lessThan(all));
      expect(_suggestionOpacity(tester), 1, reason: 'it does not fade again');

      await tester.pump(Durations.short2 ~/ 2);
      await tester.pump(const Duration(milliseconds: 1));
      final narrowed = _suggestionRoom(tester);
      expect(narrowed, lessThan(narrowing));
      await tester.pump(Durations.short2);
      expect(_suggestionRoom(tester), narrowed);
    });

    testWidgets('the keys pick from them while they come as they do at rest', (
      tester,
    ) async {
      final native = await openRoom(tester);
      await tester.showKeyboard(_composer);
      final field = tester.widget<TextField>(_composer);

      type(tester, typed('/m'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 20));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      final pickedWhileComing = field.controller!.text;
      await tester.pumpAndSettle();

      type(tester, typed('/m'));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(pickedWhileComing, startsWith('/md'));
      expect(field.controller!.text, pickedWhileComing);
      expect(native.argsOf('send_message'), isEmpty);
    });

    testWidgets('fade away out of reach once one is picked, and leave no '
        'animation behind', (tester) async {
      await openRoom(tester);
      await tester.showKeyboard(_composer);
      type(tester, typed('/m'));
      await tester.pumpAndSettle();
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump(Durations.short2 ~/ 2);
      expect(_suggestionOpacity(tester), inExclusiveRange(0, 1));
      expect(find.text('/md').hitTestable(), findsNothing);

      await tester.pumpAndSettle();
      expect(find.text('/md'), findsNothing);
      expect(controllers.ownMotion, isNotEmpty);
      expect(controllers.undisposedOwnMotion, isEmpty);
    });

    testWidgets('come and go at once under reduced motion', (tester) async {
      await openRoom(tester, reducedMotion: true);
      await tester.showKeyboard(_composer);
      final controllers = AnimationControllerWatch();
      addTearDown(controllers.dispose);

      type(tester, typed('/'));
      await tester.pump();
      expect(_suggestionOpacity(tester), 1);
      expect(_suggestionRise(tester), 0);
      final all = _suggestionRoom(tester);
      expect(all, greaterThan(0));

      type(tester, typed('/m'));
      await tester.pump();
      expect(_suggestionRoom(tester), lessThan(all));

      type(tester, typed('/m '));
      await tester.pump();
      expect(find.text('/md'), findsNothing);
      expect(controllers.ownMotion, isEmpty);
    });
  });
}
