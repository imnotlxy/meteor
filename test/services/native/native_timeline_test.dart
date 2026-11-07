import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/services/native/meteor_native.dart';
import 'package:meteor/services/native/native_timeline.dart';
import 'package:meteor/services/sign_out.dart';

import '../../support/fake_native.dart';

/// Stands in for Rust's timeline snapshots: each timeline key maps to the
/// revisions of its items, and every item read counts as one decode.
class _FakeNative extends FakeNative {
  _FakeNative() : super(logsOut: true);

  final Map<String, List<int>> revisionsByKey = {};
  final List<int> decodedRevisions = [];
  final List<String> snapshotAccounts = [];
  final List<String> _openSnapshots = [];
  final List<Pointer<NativeType>> _allocations = [];
  @override
  Pointer<Void> timelineSnapshot(
    Pointer<Uint8> account,
    int accountLength,
    Pointer<Uint8> key,
    int keyLength,
  ) {
    snapshotAccounts.add(utf8.decode(account.asTypedList(accountLength)));
    final timelineKey = utf8.decode(key.asTypedList(keyLength));
    if (!revisionsByKey.containsKey(timelineKey)) {
      return nullptr;
    }
    _openSnapshots.add(timelineKey);
    return Pointer.fromAddress(_openSnapshots.length);
  }

  List<int> _revisions(Pointer<Void> snapshot) =>
      revisionsByKey[_openSnapshots[snapshot.address - 1]]!;

  @override
  int snapshotLen(Pointer<Void> snapshot) => _revisions(snapshot).length;

  /// The index the snapshots report as the oldest unread message, by key.
  final Map<String, int> readMarkerIndexByKey = {};

  @override
  int snapshotReadMarkerIndex(Pointer<Void> snapshot) =>
      readMarkerIndexByKey[_openSnapshots[snapshot.address - 1]] ?? -1;

  @override
  int snapshotItemRevision(Pointer<Void> snapshot, int index) =>
      _revisions(snapshot)[index];

  @override
  MeteorSlice snapshotItemBytes(Pointer<Void> snapshot, int index) {
    final revision = _revisions(snapshot)[index];
    decodedRevisions.add(revision);
    final bytes = utf8.encode(jsonEncode(_messageJson('\$event$revision')));
    final data = malloc<Uint8>(bytes.length);
    data.asTypedList(bytes.length).setAll(0, bytes);
    final slice = malloc<MeteorSlice>();
    slice.ref
      ..ptr = data
      ..len = bytes.length;
    _allocations
      ..add(data)
      ..add(slice);
    return slice.ref;
  }

  @override
  void snapshotRelease(Pointer<Void> snapshot) {}

  void dispose() {
    for (final allocation in _allocations) {
      malloc.free(allocation);
    }
  }
}

Map<String, Object?> _messageJson(String id) => {
  'id': id,
  'isSystem': false,
  'senderId': '@tpl1:localhost',
  'senderName': 'tpl1',
  'body': 'decrypted secret',
  'timestampMillis': 0,
  'isMe': false,
  'isHighlighted': false,
  'canDelete': false,
  'canEdit': false,
  'canForward': false,
  'isPinned': false,
  'canPin': false,
  'isEdited': false,
  'isVoiceMessage': false,
  'isUnableToDecrypt': false,
  'isSticker': false,
  'isSpoiler': false,
  'reactions': <Object>[],
  'readReceipts': <Object>[],
  'audioWaveform': <Object>[],
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeNative native;
  final timelines = <NativeTimeline>[];

  NativeTimeline timeline(String roomId, {String? threadRootEventId}) {
    final timeline = NativeTimeline(
      roomId,
      threadRootEventId: threadRootEventId,
    );
    timelines.add(timeline);
    return timeline;
  }

  List<ChatMessage> read(NativeTimeline timeline) => timeline.readMessages()!;

  setUp(() {
    native = _FakeNative();
    MeteorNative.instanceForTesting = native;
  });

  tearDown(() {
    for (final timeline in timelines) {
      timeline.dispose();
    }
    timelines.clear();
    NativeTimeline.clearSessionState();
    MeteorNative.instanceForTesting = null;
    native.dispose();
  });

  group('across accounts', () {
    test('reads the snapshots of the account it was made for', () {
      native.emit('foreground_account', 'a');
      native.revisionsByKey['!a'] = [1];
      final ofA = timeline('!a');

      native.emit('foreground_account', 'b');
      read(ofA);
      read(timeline('!a'));

      expect(native.snapshotAccounts, ['a', 'b']);
    });

    test('does not take the messages of the same room of another', () {
      native.emit('foreground_account', 'a');
      native.revisionsByKey['!a'] = [1];
      final ofA = read(timeline('!a'));

      native.emit('foreground_account', 'b');
      final ofB = read(timeline('!a'));

      expect(native.decodedRevisions, [1, 1]);
      expect(ofB[0], isNot(same(ofA[0])));
    });

    test('hears only of its own account, also of the same room', () async {
      native.emit('foreground_account', 'a');
      final ofA = timeline('!a');
      final revisions = <int>[];
      final lifecycle = <TimelineLifecycle>[];
      final subscriptions = [
        ofA.changes.listen(revisions.add),
        ofA.lifecycle.listen(lifecycle.add),
      ];

      native.emit('foreground_account', 'b');
      native.emit('timeline_changed', {
        'timelineKey': '!a',
        'revision': 2,
      }, 'b');
      native.emit('timeline_history_gap', {
        'timelineKey': '!a',
        'filled': false,
        'reachedStart': false,
      }, 'b');
      native.emit('timeline_changed', {
        'timelineKey': '!a',
        'revision': 3,
      }, 'a');
      await pumpEventQueue();
      await Future.wait(subscriptions.map((s) => s.cancel()));

      expect(revisions, [3]);
      expect(lifecycle, isEmpty);
    });

    for (final code in ['sessionEnded', 'network']) {
      test('leaves no error behind when closing fails with $code', () async {
        final failure = NativeCommandResult(
          ok: false,
          error: 'failed',
          json: null,
          bytes: null,
          errorCode: code,
        );
        native.responses
          ..['focused_timeline_open'] = <String, Object?>{}
          ..['timeline_close'] = failure
          ..['thread_timeline_close'] = failure
          ..['focused_timeline_close'] = failure;
        final views = [
          NativeTimeline('!a'),
          NativeTimeline('!a', threadRootEventId: r'$root'),
          NativeTimeline('!a', focusedEventId: r'$event'),
        ];
        await Future.wait(views.map((view) => view.open()));

        for (final view in views) {
          view.dispose();
        }
        await pumpEventQueue();

        expect(
          native.commands.map((command) => command.name),
          containsAll([
            'timeline_close',
            'thread_timeline_close',
            'focused_timeline_close',
          ]),
        );
      });
    }

    test('closes on its own account after a switch', () async {
      native.emit('foreground_account', 'a');
      final ofA = timeline('!a');
      await ofA.open();

      native.emit('foreground_account', 'b');
      timelines.removeLast().dispose();
      await pumpEventQueue();

      final close = native.commands.lastWhere(
        (command) => command.name == 'timeline_close',
      );
      expect(close.accountId, 'a');
    });
  });

  test('a reopened room reuses the messages it decoded before', () {
    native.revisionsByKey['!a'] = [1, 2];
    final first = read(timeline('!a'));
    timelines.removeLast().dispose();

    final reopened = read(timeline('!a'));

    expect(native.decodedRevisions, [1, 2]);
    expect(reopened[0], same(first[0]));
    expect(reopened[1], same(first[1]));
  });

  group('closing a timeline several views share', () {
    int closes() => native.commands
        .where((command) => command.name == 'thread_timeline_close')
        .length;

    test('a thread stays open until its last view closes', () async {
      final first = timeline('!a', threadRootEventId: r'$root');
      final second = timeline('!a', threadRootEventId: r'$root');
      await first.open();
      await second.open();

      timelines.remove(first);
      first.dispose();
      await pumpEventQueue();
      expect(closes(), 0);

      timelines.remove(second);
      second.dispose();
      await pumpEventQueue();
      expect(closes(), 1);
    });

    test('a view that never opened closes nothing of the others', () async {
      final opened = timeline('!a', threadRootEventId: r'$root');
      await opened.open();
      final unopened = timeline('!a', threadRootEventId: r'$root');

      timelines.remove(unopened);
      unopened.dispose();
      timelines.remove(opened);
      opened.dispose();
      await pumpEventQueue();

      expect(closes(), 2);
    });
  });

  test('names the message the read marker of the snapshot read precedes', () {
    native.revisionsByKey['!a'] = [1, 2, 3];
    final view = timeline('!a');
    read(view);
    expect(view.readMarkerMessageId, isNull);

    native.readMarkerIndexByKey['!a'] = 1;
    read(view);
    expect(view.readMarkerMessageId, '\$event2');

    native.readMarkerIndexByKey.remove('!a');
    read(view);
    expect(view.readMarkerMessageId, isNull);
  });

  test('decodes only the items whose revision changed', () {
    native.revisionsByKey['!a'] = [1, 2];
    final view = timeline('!a');
    final before = read(view);

    native.revisionsByKey['!a'] = [1, 3];
    final after = read(view);

    expect(native.decodedRevisions, [1, 2, 3]);
    expect(after[0], same(before[0]));
    expect(after[1], isNot(same(before[1])));
  });

  test('keeps the decodes of the ten most recently read timelines', () {
    for (var room = 0; room <= 10; room++) {
      native.revisionsByKey['!$room'] = [room];
      read(timeline('!$room'));
    }
    native.decodedRevisions.clear();

    read(timeline('!10'));
    read(timeline('!1'));
    expect(native.decodedRevisions, isEmpty);

    read(timeline('!0'));
    expect(native.decodedRevisions, [0]);
  });

  test('a closed thread drops its decodes', () {
    native.revisionsByKey['!a|thread|\$root'] = [1];
    read(timeline('!a', threadRootEventId: '\$root'));
    timelines.removeLast().dispose();

    read(timeline('!a', threadRootEventId: '\$root'));

    expect(native.decodedRevisions, [1, 1]);
  });

  group('no decoded message outlives the account', () {
    late SignOutController controller;

    setUp(() {
      controller = SignOutController(
        removePusher: () async {},
        discardPushRegistration: () async {},
      )..start();
      native.revisionsByKey['!a'] = [1];
      read(timeline('!a'));
    });

    tearDown(() => controller.dispose());

    test('after signing out', () async {
      await controller.signOut();
      await pumpEventQueue();

      read(timeline('!a'));
      expect(native.decodedRevisions, [1, 1]);
    });

    test('after the server revoked the session', () async {
      native.emit('logged_out');
      await pumpEventQueue();

      read(timeline('!a'));
      expect(native.decodedRevisions, [1, 1]);
    });
  });
}
