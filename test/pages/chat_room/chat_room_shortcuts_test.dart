import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/models/focused_timeline.dart';
import 'package:meteor/pages/chat_room/chat_room_page.dart';
import 'package:meteor/pages/chat_room/message_search.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/shortcuts/app_shortcuts.dart';

const _roomId = '!shortcuts:localhost';

/// Answers every hub command with an empty success, so the page can run
/// without the Rust library.
class _FakeNative extends MeteorNative {
  _FakeNative() : super.forTesting();

  final StreamController<NativeEvent> _events = StreamController.broadcast();

  @override
  Stream<NativeEvent> get events => _events.stream;

  @override
  Future<NativeCommandResult> command(
    String name, [
    Map<String, Object?> args = const {},
    Uint8List? payload,
  ]) async {
    return NativeCommandResult(
      ok: true,
      error: null,
      json: switch (name) {
        'pinned_messages' => jsonEncode({
          'roomId': _roomId,
          'canPin': false,
          'isLoading': false,
          'messages': <Object>[],
        }),
        'typing_users' => jsonEncode({'roomId': _roomId, 'users': <Object>[]}),
        _ => null,
      },
      bytes: null,
    );
  }
}

class _FakeTimeline implements ChatTimelineSource {
  final StreamController<int> _changes = StreamController.broadcast();

  @override
  String? get focusedEventId => null;

  @override
  Stream<int> get changes => _changes.stream;

  @override
  Stream<TimelineLifecycle> get lifecycle => const Stream.empty();

  @override
  Future<bool> fetchReplyDetails(String replyEventId) async => true;

  @override
  Future<FocusedTimelineOpening> open() async => const FocusedTimelineOpening();

  @override
  Future<bool> loadPrevious(int limit) async => true;

  @override
  Future<bool> loadNext(int limit) async => true;

  @override
  List<ChatMessage>? readMessages() => [
    ChatMessage(
      id: 'id0',
      eventId: r'$event0',
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'hello',
      timestamp: DateTime(2026, 10, 30, 12),
    ),
  ];

  @override
  void dispose() {}
}

/// A focused timeline whose opening the test finishes, recording whether
/// the page released it.
class _PendingFocusedTimeline extends _FakeTimeline {
  @override
  final String focusedEventId;
  final Completer<FocusedTimelineOpening> opening = Completer();
  bool isDisposed = false;

  _PendingFocusedTimeline(this.focusedEventId);

  @override
  Future<FocusedTimelineOpening> open() => opening.future;

  @override
  List<ChatMessage>? readMessages() => [
    ChatMessage(
      id: focusedEventId,
      eventId: focusedEventId,
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'old',
      timestamp: DateTime(2026, 10, 1),
    ),
  ];

  @override
  void dispose() => isDisposed = true;
}

/// Runs the real chat room under the app's shortcut bindings, standing in
/// for the room list only by counting room switcher requests.
void main() {
  late List<Type> roomListIntents;
  late List<_PendingFocusedTimeline> focusedTimelines;

  setUp(() {
    MeteorNative.instanceForTesting = _FakeNative();
    roomListIntents = [];
    focusedTimelines = [];
  });
  tearDown(() => MeteorNative.instanceForTesting = null);

  Future<void> pumpRoom(WidgetTester tester) async {
    tester.view.physicalSize = const Size(600, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final settings = AppSettingsController(dataDir: Directory.systemTemp.path);
    addTearDown(settings.dispose);
    await tester.pumpWidget(
      AppSettingsScope(
        controller: settings,
        child: MaterialApp(
          localizationsDelegates: appLocalizationsDelegates,
          supportedLocales: appSupportedLocales,
          builder: (context, child) => AppShortcuts(child: child!),
          home: Actions(
            actions: {
              OpenRoomSwitcherIntent: CallbackAction<OpenRoomSwitcherIntent>(
                onInvoke: (_) => roomListIntents.add(OpenRoomSwitcherIntent),
              ),
            },
            child: ChatRoomPage(
              roomId: _roomId,
              roomName: 'Room',
              focusComposerOnOpen: true,
              timelineFactory: (roomId, {threadRootEventId, focusedEventId}) {
                if (focusedEventId == null) {
                  return _FakeTimeline();
                }
                final timeline = _PendingFocusedTimeline(focusedEventId);
                focusedTimelines.add(timeline);
                return timeline;
              },
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  EditableTextState focusedEditable() => FocusManager
      .instance
      .primaryFocus!
      .context!
      .findAncestorStateOfType<EditableTextState>()!;

  Future<void> typeIntoComposer(
    WidgetTester tester,
    String text, {
    required TextSelection selection,
  }) async {
    focusedEditable().widget.controller.value = TextEditingValue(
      text: text,
      selection: selection,
    );
    await tester.pump();
  }

  Future<void> pressPrimary(WidgetTester tester, LogicalKeyboardKey key) async {
    final modifier = defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(modifier);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(modifier);
    await tester.pumpAndSettle();
  }

  testWidgets('primary+K asks for a link when composer text is selected', (
    tester,
  ) async {
    await pumpRoom(tester);
    await typeIntoComposer(
      tester,
      'hello world',
      selection: const TextSelection(baseOffset: 0, extentOffset: 5),
    );

    await pressPrimary(tester, LogicalKeyboardKey.keyK);

    expect(find.byType(Dialog), findsOneWidget);
    expect(roomListIntents, isEmpty);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('primary+K opens the room switcher without a selection', (
    tester,
  ) async {
    await pumpRoom(tester);
    await typeIntoComposer(
      tester,
      'hello',
      selection: const TextSelection.collapsed(offset: 5),
    );

    await pressPrimary(tester, LogicalKeyboardKey.keyK);

    expect(find.byType(Dialog), findsNothing);
    expect(roomListIntents, [OpenRoomSwitcherIntent]);
  }, variant: TargetPlatformVariant.desktop());

  testWidgets('the composer has focus again after closing message search', (
    tester,
  ) async {
    await pumpRoom(tester);
    final composer = FocusManager.instance.primaryFocus;
    expect(focusedEditable(), isNotNull);

    await pressPrimary(tester, LogicalKeyboardKey.keyF);
    expect(find.byType(RoomMessageSearchPage), findsOneWidget);
    expect(FocusManager.instance.primaryFocus, isNot(composer));

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    expect(find.byType(RoomMessageSearchPage), findsNothing);
    expect(FocusManager.instance.primaryFocus, composer);
  }, variant: TargetPlatformVariant.desktop());

  group('a search result still loading into a focused timeline', () {
    ChatMessage oldMessage(String eventId) => ChatMessage(
      id: eventId,
      eventId: eventId,
      senderId: '@bob:localhost',
      senderName: 'bob',
      body: 'old',
      timestamp: DateTime(2026, 10, 1),
    );

    Future<RoomMessageSearchPage> openSearch(WidgetTester tester) async {
      await pumpRoom(tester);
      await pressPrimary(tester, LogicalKeyboardKey.keyF);
      return tester.widget<RoomMessageSearchPage>(
        find.byType(RoomMessageSearchPage),
      );
    }

    testWidgets('is released once ready after the search page closed', (
      tester,
    ) async {
      final search = await openSearch(tester);
      final prepared = search.prepareResult!(oldMessage(r'$old'));

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(RoomMessageSearchPage), findsNothing);

      focusedTimelines.single.opening.complete(const FocusedTimelineOpening());
      expect(await prepared, isFalse);
      expect(focusedTimelines.single.isDisposed, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('is released when a newer result replaces it', (tester) async {
      final search = await openSearch(tester);
      final first = search.prepareResult!(oldMessage(r'$first'));
      final second = search.prepareResult!(oldMessage(r'$second'));
      final [firstTimeline, secondTimeline] = focusedTimelines;

      secondTimeline.opening.complete(const FocusedTimelineOpening());
      expect(await second, isTrue);
      firstTimeline.opening.complete(const FocusedTimelineOpening());
      expect(await first, isFalse);
      expect(firstTimeline.isDisposed, isTrue);
      expect(secondTimeline.isDisposed, isFalse);

      final third = search.prepareResult!(oldMessage(r'$third'));
      expect(secondTimeline.isDisposed, isTrue);
      focusedTimelines.last.opening.complete(const FocusedTimelineOpening());
      expect(await third, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(focusedTimelines.last.isDisposed, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('is released when the search page discards it', (tester) async {
      final search = await openSearch(tester);
      final ready = search.prepareResult!(oldMessage(r'$ready'));
      focusedTimelines.single.opening.complete(const FocusedTimelineOpening());
      expect(await ready, isTrue);

      search.discardPreparedResult!();
      expect(focusedTimelines.single.isDisposed, isTrue);

      final pending = search.prepareResult!(oldMessage(r'$pending'));
      search.discardPreparedResult!();
      focusedTimelines.last.opening.complete(const FocusedTimelineOpening());
      expect(await pending, isFalse);
      expect(focusedTimelines.last.isDisposed, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });
}
