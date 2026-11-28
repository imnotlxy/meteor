import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/services/composer_drafts.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/formatting/message_quote.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

class _MemoryBackend implements ComposerDraftBackend {
  final Map<(String, String?, ComposerDraftSlot), ComposerDraft> drafts = {};
  final List<String> log = [];
  bool failLoads = false;
  bool failEditLoads = false;
  bool failSaves = false;

  /// Holds loads or saves back until completed.
  Completer<void>? loadGate;
  Completer<void>? saveGate;

  ComposerDraft? message(String roomId, String? thread) =>
      drafts[(roomId, thread, ComposerDraftSlot.message)];

  ComposerDraft? edit(String roomId, String? thread) =>
      drafts[(roomId, thread, ComposerDraftSlot.edit)];

  @override
  Future<ComposerDraft?> load(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
  ) async {
    log.add('load $roomId $threadRootEventId ${slot.name}');
    await loadGate?.future;
    if (failLoads || (failEditLoads && slot == ComposerDraftSlot.edit)) {
      throw StateError('no client');
    }
    return drafts[(roomId, threadRootEventId, slot)];
  }

  @override
  Future<void> save(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
    ComposerDraft draft,
  ) async {
    log.add('save $roomId $threadRootEventId ${slot.name} ${draft.plainText}');
    await saveGate?.future;
    if (failSaves) throw StateError('disk full');
    if (draft.isEmpty) {
      drafts.remove((roomId, threadRootEventId, slot));
    } else {
      drafts[(roomId, threadRootEventId, slot)] = draft;
    }
  }

  @override
  String? accountId = '@me:localhost';

  final Map<String, List<LeftComposerDraft>> kept = {};

  @override
  Future<void> keep(String accountId, List<LeftComposerDraft> drafts) async {
    kept.putIfAbsent(accountId, () => []).addAll(drafts);
  }
}

ComposerDraft _edit(String text, String eventId) =>
    ComposerDraft(plainText: text, target: ComposerDraftTarget.edit(eventId));

void main() {
  group('ComposerDraft JSON', () {
    test('round-trips text, HTML and every target kind', () {
      for (final target in [
        null,
        const ComposerDraftTarget.reply(r'$reply:localhost'),
        const ComposerDraftTarget.edit(r'$edit:localhost'),
      ]) {
        final draft = ComposerDraft(
          plainText: 'hi there',
          htmlText: '<strong>hi</strong> there',
          target: target,
        );
        expect(ComposerDraft.fromJson(draft.toJson()), draft);
      }
    });

    test('matches the Rust DTO shape', () {
      final draft = ComposerDraft.fromJson({
        'plainText': 'hi',
        'htmlText': null,
        'target': {'kind': 'reply', 'eventId': r'$e:localhost'},
      });
      expect(draft.target, const ComposerDraftTarget.reply(r'$e:localhost'));
      expect(draft.htmlText, isNull);
    });
  });

  group('mergeComposerDrafts', () {
    test('puts the unsent message first and keeps the current target', () {
      final merged = mergeComposerDrafts(
        const ComposerDraft(
          plainText: 'first',
          htmlText: '<strong>first</strong>',
          target: ComposerDraftTarget.edit(r'$old'),
        ),
        const ComposerDraft(
          plainText: 'a < b',
          target: ComposerDraftTarget.reply(r'$e'),
        ),
      );
      expect(merged.plainText, 'first\na < b');
      expect(merged.target, const ComposerDraftTarget.reply(r'$e'));
      final content = composerContentOf(merged);
      expect(content.text.text, 'first\na < b');
      expect(content.text.spansOf(TextFormat.bold).single.end, 5);
    });

    test('an empty composer gets the unsent message as it was', () {
      const unsent = ComposerDraft(
        plainText: 'first',
        target: ComposerDraftTarget.reply(r'$old'),
      );
      expect(mergeComposerDrafts(unsent, ComposerDraft.empty), unsent);
      expect(mergeComposerDrafts(unsent, unsent), unsent);
    });

    test('an empty composer keeps the reply it shows', () {
      final merged = mergeComposerDrafts(
        const ComposerDraft(plainText: 'first'),
        const ComposerDraft(
          plainText: '',
          target: ComposerDraftTarget.reply(r'$e'),
        ),
      );
      expect(merged.plainText, 'first');
      expect(merged.target, const ComposerDraftTarget.reply(r'$e'));
    });
  });

  group('composer content', () {
    test('formatting and mentions survive a draft round trip', () {
      final text = FormattedText('hello @Alice', [
        const FormatSpan(TextFormat.bold, 0, 5),
      ]);
      final draft = composerDraftOf(
        text,
        mentions: [
          const MentionTarget(userId: '@alice:localhost', displayName: 'Alice'),
        ],
        target: const ComposerDraftTarget.reply(r'$e:localhost'),
      );

      expect(draft.plainText, 'hello @Alice');
      expect(draft.htmlText, contains('<strong>hello</strong>'));
      final restored = composerContentOf(draft);
      expect(restored.text.text, 'hello @Alice');
      expect(restored.text.spansOf(TextFormat.bold).single.end, 5);
      expect(restored.mentions.single.userId, '@alice:localhost');
    });

    test('Markdown is kept as typed instead of being rendered', () {
      final draft = composerDraftOf(FormattedText('**not bold yet**'));
      expect(draft.htmlText, isNull);
      expect(composerContentOf(draft).text.text, '**not bold yet**');
    });

    test('blank composer gives an empty draft', () {
      expect(composerDraftOf(FormattedText('  \n')).isEmpty, isTrue);
    });

    test('a blank edit still belongs to the edit slot', () {
      final draft = composerDraftOf(
        FormattedText(''),
        target: const ComposerDraftTarget.edit(r'$e'),
      );
      expect(draft.isEmpty, isTrue);
      expect(draft.slot, ComposerDraftSlot.edit);
      expect(
        composerDraftOf(FormattedText('')).slot,
        ComposerDraftSlot.message,
      );
    });
  });

  late _MemoryBackend backend;
  late ComposerDraftRegistry registry;

  setUp(() {
    backend = _MemoryBackend();
    registry = ComposerDraftRegistry(backend);
  });

  // Not awaited: the writes of a widget test run in its fake time, which has
  // ended by now.
  tearDown(() => unawaited(registry.clear()));

  ComposerDraftAttachment attach(
    String roomId, [
    String? thread,
    bool Function()? isComposerBusy,
  ]) => registry.attach(roomId, thread, isComposerBusy: isComposerBusy);

  Future<ComposerDraftController> loaded(
    String roomId, [
    String? thread,
  ]) async {
    final drafts = attach(roomId, thread).controller;
    await drafts.loaded;
    return drafts;
  }

  void store(String roomId, ComposerDraft draft, [String? thread]) =>
      backend.drafts[(roomId, thread, draft.slot)] = draft;

  const reply = ComposerDraft(
    plainText: 'half written',
    target: ComposerDraftTarget.reply(r'$r'),
  );

  group('ComposerDraftController', () {
    testWidgets('saves after the debounce, not on every keystroke', (
      tester,
    ) async {
      final drafts = registry.attach('!a', null).controller;
      await tester.runAsync(() => drafts.loaded);

      drafts.updateShown(const ComposerDraft(plainText: 'h'));
      await tester.pump(const Duration(milliseconds: 200));
      drafts.updateShown(const ComposerDraft(plainText: 'hi'));
      await tester.pump(const Duration(milliseconds: 200));
      expect(backend.drafts, isEmpty);

      await tester.pump(const Duration(milliseconds: 400));
      expect(backend.message('!a', null)?.plainText, 'hi');
      expect(backend.log.where((e) => e.startsWith('save')), hasLength(1));
    });

    test('never overwrites the stored draft before it was loaded', () async {
      store('!a', const ComposerDraft(plainText: 'kept'));
      final drafts = attach('!a').controller;
      expect(drafts.isLoaded, isFalse);

      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'kept');
      expect(drafts.message.plainText, 'kept');
    });

    test('keeps rooms and threads apart', () async {
      for (final (room, thread, text) in [
        ('!a', null, 'main'),
        ('!a', r'$root', 'thread'),
        ('!b', null, 'other'),
      ]) {
        final attachment = attach(room, thread);
        await attachment.controller.loaded;
        attachment.controller.updateShown(ComposerDraft(plainText: text));
        await attachment.detach();
      }

      expect(backend.message('!a', null)?.plainText, 'main');
      expect(backend.message('!a', r'$root')?.plainText, 'thread');
      expect(backend.message('!b', null)?.plainText, 'other');
      expect(backend.message('!b', r'$root'), isNull);
    });

    test('a page reopened at once shows the drafts held in memory', () async {
      final closing = attach('!a');
      await closing.controller.loaded;
      closing.controller.updateShown(const ComposerDraft(plainText: 'unsent'));
      unawaited(closing.detach());

      final reopened = attach('!a').controller;
      expect(reopened, same(closing.controller));
      expect(reopened.message.plainText, 'unsent');
    });

    test(
      'an idle controller is dropped and loads again from storage',
      () async {
        final closing = attach('!a');
        await closing.controller.loaded;
        closing.controller.updateShown(
          const ComposerDraft(plainText: 'unsent'),
        );
        await closing.detach();
        await pumpEventQueue();

        final reopened = attach('!a').controller;
        expect(reopened, isNot(same(closing.controller)));
        await reopened.loaded;
        expect(reopened.message.plainText, 'unsent');
      },
    );

    test('a sent draft is cleared once sending succeeded', () async {
      final drafts = await loaded('!a', r'$root');
      drafts.updateShown(
        const ComposerDraft(
          plainText: 'hello',
          target: ComposerDraftTarget.reply(r'$e'),
        ),
      );
      await drafts.flush();

      final send = drafts.beginSend();
      expect(drafts.message, ComposerDraft.empty);
      await drafts.flush();
      expect(
        backend.message('!a', r'$root')?.plainText,
        'hello',
        reason: 'kept until the send is confirmed',
      );

      send.succeeded();
      await drafts.flush();
      expect(backend.drafts, isEmpty);
    });

    test('text typed while sending is not cleared by the send', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'first'));
      final send = drafts.beginSend();
      drafts.updateShown(const ComposerDraft(plainText: 'second'));
      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'first\nsecond');

      send.succeeded();
      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'second');
    });

    test('a send finishing after the room was reopened keeps the newer '
        'draft', () async {
      final closing = attach('!a');
      await closing.controller.loaded;
      closing.controller.updateShown(const ComposerDraft(plainText: 'first'));
      final send = closing.controller.beginSend();
      await closing.detach();

      final reopened = attach('!a').controller;
      reopened.updateShown(const ComposerDraft(plainText: 'second'));
      await reopened.flush();

      send.succeeded();
      await reopened.flush();
      expect(backend.message('!a', null)?.plainText, 'second');
    });

    test(
      'content sent before its debounced save is stored right away',
      () async {
        final attachment = attach('!a');
        await attachment.controller.loaded;
        attachment.controller.updateShown(
          const ComposerDraft(plainText: 'quick'),
        );
        final send = attachment.controller.beginSend();
        await attachment.detach();
        expect(backend.message('!a', null)?.plainText, 'quick');

        send.failed();
        await attachment.controller.flush();
        expect(backend.message('!a', null)?.plainText, 'quick');
      },
    );

    test('a failed send goes back in front of what was typed since', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'first'));
      final send = drafts.beginSend();
      drafts.updateShown(reply);
      var notified = 0;
      drafts.addListener(() => notified++);

      send.failed();
      await drafts.flush();
      expect(notified, greaterThan(0));
      expect(drafts.message.plainText, 'first\nhalf written');
      expect(drafts.message.target, reply.target);
      expect(backend.message('!a', null), drafts.message);
    });

    test(
      'a failed send of a closed room is merged into its stored draft',
      () async {
        final attachment = attach('!a');
        await attachment.controller.loaded;
        attachment.controller.updateShown(
          const ComposerDraft(plainText: 'first'),
        );
        final send = attachment.controller.beginSend();
        attachment.controller.updateShown(
          const ComposerDraft(plainText: 'second'),
        );
        await attachment.detach();

        send.failed();
        await attachment.controller.flush();
        expect(backend.message('!a', null)?.plainText, 'first\nsecond');
      },
    );

    test('typing while the draft loads goes after the stored draft', () async {
      store('!a', const ComposerDraft(plainText: 'old'));
      backend.loadGate = Completer();
      final attachment = attach('!a');
      attachment.controller.updateShown(const ComposerDraft(plainText: 'new'));
      final closing = attachment.detach();

      backend.loadGate!.complete();
      await closing;
      expect(backend.message('!a', null)?.plainText, 'old\nnew');
    });

    test('a failed write is retried by the next flush', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'typed'));
      backend.failSaves = true;
      await drafts.flush();
      expect(backend.drafts, isEmpty);

      backend.failSaves = false;
      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'typed');
    });

    test(
      'a controller whose write failed is kept until it is written',
      () async {
        final attachment = attach('!a');
        await attachment.controller.loaded;
        attachment.controller.updateShown(
          const ComposerDraft(plainText: 'typed'),
        );
        backend.failSaves = true;
        await attachment.detach();
        await pumpEventQueue();
        expect(attach('!a').controller, same(attachment.controller));

        backend.failSaves = false;
        await registry.flushAll();
        expect(backend.message('!a', null)?.plainText, 'typed');
      },
    );

    test('flushing again waits for the write in progress', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'typed'));
      backend.saveGate = Completer();
      final first = drafts.flush();
      await pumpEventQueue();
      var isSecondDone = false;
      final second = drafts.flush().then((_) => isSecondDone = true);

      await pumpEventQueue();
      expect(isSecondDone, isFalse);
      backend.saveGate!.complete();
      await first;
      await second;
      expect(backend.message('!a', null)?.plainText, 'typed');
    });

    test('a slot that could not be loaded is read again before it is '
        'saved', () async {
      store('!a', const ComposerDraft(plainText: 'kept'));
      backend.failLoads = true;
      final attachment = attach('!a');
      await attachment.controller.loaded;
      expect(attachment.controller.message.isEmpty, isTrue);
      attachment.controller.updateShown(
        const ComposerDraft(plainText: 'typed'),
      );
      await attachment.controller.flush();
      expect(backend.message('!a', null)?.plainText, 'kept');

      backend.failLoads = false;
      await attachment.detach();
      expect(attachment.controller.message.plainText, 'kept\ntyped');
      expect(backend.message('!a', null)?.plainText, 'kept\ntyped');
    });

    test(
      'a controller whose slot stays unreadable keeps what was typed',
      () async {
        backend.failLoads = true;
        final attachment = attach('!a');
        await attachment.controller.loaded;
        attachment.controller.updateShown(
          const ComposerDraft(plainText: 'typed'),
        );
        await attachment.detach();
        expect(backend.drafts, isEmpty);

        backend.failLoads = false;
        final reopened = attach('!a');
        expect(reopened.controller, same(attachment.controller));
        await reopened.detach();
        expect(backend.message('!a', null)?.plainText, 'typed');
      },
    );

    test('a slot left alone after loading failed is not overwritten', () async {
      store('!a', _edit('fixed', r'$e'));
      backend.failLoads = true;
      final attachment = attach('!a');
      await attachment.controller.loaded;
      attachment.controller.updateShown(
        const ComposerDraft(plainText: 'typed'),
      );
      await attachment.detach();
      expect(backend.edit('!a', null)?.plainText, 'fixed');
    });

    test('nothing is written for an account that signed out', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'typed'));
      registry.clear();
      await drafts.flush();
      expect(backend.drafts, isEmpty);
    });
  });

  group('two draft slots', () {
    test('an edit is stored apart from the message being written', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(reply);
      drafts.startEdit(_edit('original', r'$e'));
      expect(drafts.isEditing, isTrue);
      expect(drafts.shown, _edit('original', r'$e'));
      drafts.updateShown(_edit('fixed', r'$e'));
      await drafts.flush();
      expect(backend.message('!a', null), reply);
      expect(backend.edit('!a', null), _edit('fixed', r'$e'));
    });

    test('editing the same message again continues its edit', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('original', r'$e'));
      drafts.updateShown(_edit('fixed', r'$e'));
      drafts.startEdit(_edit('original', r'$e'));
      expect(drafts.edit.plainText, 'fixed');

      drafts.startEdit(_edit('other', r'$other'));
      expect(drafts.edit, _edit('other', r'$other'));
    });

    test('cancelling an edit clears only the edit slot', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(reply);
      drafts.startEdit(_edit('fixed', r'$e'));
      await drafts.flush();

      drafts.closeEdit();
      expect(drafts.shown, reply);
      await drafts.flush();
      expect(backend.edit('!a', null), isNull);
      expect(backend.message('!a', null), reply);
    });

    test('a reopened room shows its edit before the message', () async {
      store('!a', reply);
      store('!a', _edit('fixed', r'$e'));
      final drafts = await loaded('!a');
      expect(drafts.isEditing, isTrue);
      expect(drafts.shown, _edit('fixed', r'$e'));

      drafts.closeEdit();
      expect(drafts.shown, reply);
    });

    test('a committed edit clears the edit slot only', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(reply);
      drafts.startEdit(_edit('fixed', r'$e'));
      final send = drafts.beginSend();
      expect(drafts.isEditing, isFalse);
      expect(drafts.shown, reply);
      await drafts.flush();
      expect(backend.edit('!a', null)?.plainText, 'fixed');

      send.succeeded();
      await drafts.flush();
      expect(backend.edit('!a', null), isNull);
      expect(backend.message('!a', null), reply);
    });

    test('a sent message leaves the pending edit alone', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('fixed', r'$e'));
      final editSend = drafts.beginSend();
      drafts.updateShown(const ComposerDraft(plainText: 'hello'));
      editSend.failed();
      expect(drafts.hasPendingEdit, isTrue);

      drafts.beginSend().succeeded();
      await drafts.flush();
      expect(drafts.hasPendingEdit, isTrue);
      expect(backend.message('!a', null), isNull);
      expect(backend.edit('!a', null), _edit('fixed', r'$e'));
    });

    test('a failed edit takes over an idle composer', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('fixed', r'$e'));
      final send = drafts.beginSend();

      send.failed();
      await drafts.flush();
      expect(drafts.isEditing, isTrue);
      expect(drafts.shown, _edit('fixed', r'$e'));
      expect(backend.edit('!a', null), _edit('fixed', r'$e'));
      expect(backend.message('!a', null), isNull);
    });

    test(
      'a failed edit waits while another message is being written',
      () async {
        final drafts = await loaded('!a');
        drafts.startEdit(_edit('fixed', r'$e'));
        final send = drafts.beginSend();
        drafts.updateShown(reply);

        send.failed();
        await drafts.flush();
        expect(drafts.isEditing, isFalse);
        expect(drafts.hasPendingEdit, isTrue);
        expect(drafts.shown, reply);
        expect(backend.edit('!a', null), _edit('fixed', r'$e'));

        drafts.resumeEdit();
        expect(drafts.shown, _edit('fixed', r'$e'));
        drafts.closeEdit();
        expect(drafts.shown, reply);
      },
    );

    test('a failed edit waits while the composer is busy', () async {
      var isRecording = false;
      final drafts = attach('!a', null, () => isRecording).controller;
      await drafts.loaded;
      drafts.startEdit(_edit('fixed', r'$e'));
      final send = drafts.beginSend();
      isRecording = true;

      send.failed();
      await drafts.flush();
      expect(drafts.isEditing, isFalse);
      expect(drafts.hasPendingEdit, isTrue);
    });

    test('a failed edit of a closed room stays in the edit slot without '
        'touching the message', () async {
      final attachment = attach('!a');
      final drafts = attachment.controller;
      await drafts.loaded;
      drafts.updateShown(reply);
      drafts.startEdit(_edit('fixed', r'$e'));
      final send = drafts.beginSend();
      await attachment.detach();

      send.failed();
      await drafts.flush();
      expect(backend.edit('!a', null), _edit('fixed', r'$e'));
      expect(backend.message('!a', null), reply);
    });

    test('a failed write of the set-aside message is retried', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(reply);
      backend.failSaves = true;
      drafts.startEdit(_edit('fixed', r'$e'));
      await drafts.flush();
      expect(backend.drafts, isEmpty);

      backend.failSaves = false;
      await drafts.flush();
      expect(backend.message('!a', null), reply);
      expect(backend.edit('!a', null)?.plainText, 'fixed');
    });

    test('an edit started while loading keeps the stored message', () async {
      store('!a', reply);
      backend.loadGate = Completer();
      final attachment = attach('!a');
      attachment.controller.startEdit(_edit('fixed', r'$e'));
      final closing = attachment.detach();

      backend.loadGate!.complete();
      await closing;
      expect(attachment.controller.message, reply);
      expect(backend.message('!a', null), reply);
      expect(backend.edit('!a', null)?.plainText, 'fixed');
    });

    test('edit slots are kept per room and thread', () async {
      for (final (room, thread) in [
        ('!a', null),
        ('!a', r'$root'),
        ('!b', null),
      ]) {
        final attachment = attach(room, thread);
        attachment.controller.startEdit(_edit('$room $thread', r'$e'));
        await attachment.detach();
      }

      expect(backend.edit('!a', null)?.plainText, '!a null');
      expect(backend.edit('!a', r'$root')?.plainText, r'!a $root');
      expect(backend.edit('!b', null)?.plainText, '!b null');
      expect(backend.edit('!b', r'$root'), isNull);
    });
  });

  // Each of these went wrong while the drafts were kept by the chat pages.
  group('regressions', () {
    test('an older edit failing late does not replace a newer edit of the '
        'same message', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('first try', r'$e'));
      final first = drafts.beginSend();
      drafts.startEdit(_edit('original', r'$e'));
      drafts.updateShown(_edit('second try', r'$e'));
      final second = drafts.beginSend();
      drafts.updateShown(reply);

      second.failed();
      await drafts.flush();
      expect(drafts.hasPendingEdit, isTrue);
      first.failed();
      await drafts.flush();
      expect(drafts.edit, _edit('second try', r'$e'));
      expect(drafts.message, reply);
      expect(backend.edit('!a', null), _edit('second try', r'$e'));
    });

    test('an older edit failing late does not replace the pending edit of '
        'another message and is kept with the message', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('edit a', r'$a'));
      final first = drafts.beginSend();
      drafts.startEdit(_edit('edit b', r'$b'));
      final second = drafts.beginSend();
      drafts.updateShown(reply);

      second.failed();
      await drafts.flush();
      first.failed();
      await drafts.flush();
      expect(drafts.edit, _edit('edit b', r'$b'));
      expect(drafts.message.plainText, 'edit a\nhalf written');
      expect(drafts.message.target, reply.target);
      expect(backend.edit('!a', null), _edit('edit b', r'$b'));
      expect(backend.message('!a', null), drafts.message);
    });

    test('a failed edit is kept with the message while another message is '
        'being edited', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(reply);
      drafts.startEdit(_edit('edit a', r'$a'));
      final send = drafts.beginSend();
      drafts.startEdit(_edit('editing b', r'$b'));

      send.failed();
      await drafts.flush();
      expect(drafts.isEditing, isTrue);
      expect(drafts.shown, _edit('editing b', r'$b'));
      expect(drafts.message.plainText, 'edit a\nhalf written');
      expect(drafts.message.target, reply.target);
      expect(backend.message('!a', null), drafts.message);
    });

    test('a failed send returned while the reopened page is still loading '
        'is not lost', () async {
      store('!a', const ComposerDraft(plainText: 'second'));
      backend.loadGate = Completer();
      final first = attach('!a');
      first.controller.updateShown(const ComposerDraft(plainText: 'first'));
      final send = first.controller.beginSend();
      unawaited(first.detach());

      final second = attach('!a');
      send.failed();
      unawaited(second.detach());
      final third = attach('!a');
      backend.loadGate!.complete();
      await third.controller.loaded;
      await pumpEventQueue();
      expect(third.controller.message.plainText, 'first\nsecond');

      third.controller.updateShown(
        const ComposerDraft(plainText: 'first\nsecond plus'),
      );
      await third.detach();
      expect(backend.message('!a', null)?.plainText, 'first\nsecond plus');
    });

    test('flushing before loading finished waits for the content being '
        'sent', () async {
      backend.loadGate = Completer();
      final drafts = attach('!a').controller;
      drafts.updateShown(const ComposerDraft(plainText: 'sending'));
      drafts.beginSend();
      var isFlushed = false;
      final flushing = drafts.flush().then((_) => isFlushed = true);

      await pumpEventQueue();
      expect(isFlushed, isFalse);
      backend.loadGate!.complete();
      await flushing;
      expect(backend.message('!a', null)?.plainText, 'sending');
    });

    test('an edit cancelled while loading is not restored', () async {
      backend.loadGate = Completer();
      final attachment = attach('!a');
      attachment.controller.startEdit(_edit('original', r'$e'));
      attachment.controller.closeEdit();
      final closing = attachment.detach();

      backend.loadGate!.complete();
      await closing;
      expect(backend.edit('!a', null), isNull);
      expect(attachment.controller.isEditing, isFalse);
    });

    test('clearing a sent message is retried after it failed', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'sent'));
      final send = drafts.beginSend();
      await drafts.flush();
      backend.failSaves = true;
      send.succeeded();
      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'sent');

      backend.failSaves = false;
      await drafts.flush();
      expect(backend.message('!a', null), isNull);
    });

    test('clearing a committed edit is retried after it failed', () async {
      final drafts = await loaded('!a');
      drafts.startEdit(_edit('fixed', r'$e'));
      final send = drafts.beginSend();
      await drafts.flush();
      backend.failSaves = true;
      send.succeeded();
      await drafts.flush();
      expect(backend.edit('!a', null)?.plainText, 'fixed');

      backend.failSaves = false;
      await registry.flushAll();
      expect(backend.edit('!a', null), isNull);
    });

    test('a retried clear never removes a draft typed since', () async {
      final drafts = await loaded('!a');
      drafts.updateShown(const ComposerDraft(plainText: 'sent'));
      final send = drafts.beginSend();
      await drafts.flush();
      backend.failSaves = true;
      send.succeeded();
      await drafts.flush();

      backend.failSaves = false;
      drafts.updateShown(const ComposerDraft(plainText: 'next'));
      await drafts.flush();
      expect(backend.message('!a', null)?.plainText, 'next');
    });
  });
  group('partial loads and signing out', () {
    test('picking the same message while loading continues its stored '
        'edit', () async {
      store('!a', _edit('saved revision', r'$e'));
      backend.loadGate = Completer();
      final attachment = attach('!a');
      attachment.controller.startEdit(_edit('original', r'$e'));

      backend.loadGate!.complete();
      await attachment.controller.loaded;
      expect(attachment.controller.isEditing, isTrue);
      expect(attachment.controller.shown, _edit('saved revision', r'$e'));
      await attachment.detach();
      expect(backend.edit('!a', null), _edit('saved revision', r'$e'));
    });

    test('a stored edit of a message changed again while loading is kept '
        'with the message', () async {
      store('!a', _edit('saved revision', r'$e'));
      backend.loadGate = Completer();
      final attachment = attach('!a');
      attachment.controller.startEdit(_edit('original', r'$e'));
      attachment.controller.updateShown(_edit('changed', r'$e'));

      backend.loadGate!.complete();
      await attachment.detach();
      expect(attachment.controller.shown, _edit('changed', r'$e'));
      expect(backend.edit('!a', null), _edit('changed', r'$e'));
      expect(backend.message('!a', null)?.plainText, 'saved revision');
      expect(backend.message('!a', null)?.target, isNull);
    });

    test('a failed edit kept with the message after loading failed is '
        'saved', () async {
      backend.failLoads = true;
      final attachment = attach('!a');
      final drafts = attachment.controller;
      await drafts.loaded;
      backend.failLoads = false;
      drafts.startEdit(_edit('edit a', r'$a'));
      final send = drafts.beginSend();
      drafts.startEdit(_edit('edit b', r'$b'));
      await drafts.flush();

      send.failed();
      await attachment.detach();
      expect(drafts.message.plainText, 'edit a');
      expect(backend.message('!a', null)?.plainText, 'edit a');
      expect(backend.edit('!a', null), _edit('edit b', r'$b'));
    });

    test('a failed message returned after loading failed is saved', () async {
      backend.failLoads = true;
      final attachment = attach('!a');
      final drafts = attachment.controller;
      await drafts.loaded;
      backend.failLoads = false;
      drafts.updateShown(const ComposerDraft(plainText: 'unsent'));
      final send = drafts.beginSend();
      await drafts.flush();

      send.failed();
      await attachment.detach();
      expect(backend.message('!a', null)?.plainText, 'unsent');
    });

    test('a message loaded before the edit failed to load is kept', () async {
      store('!a', const ComposerDraft(plainText: 'saved message'));
      backend.failEditLoads = true;
      final attachment = attach('!a');
      await attachment.controller.loaded;
      expect(attachment.controller.message.plainText, 'saved message');

      attachment.controller.updateShown(
        const ComposerDraft(plainText: 'saved message\nnew input'),
      );
      await attachment.detach();
      expect(
        backend.message('!a', null)?.plainText,
        'saved message\nnew input',
      );
    });

    test('an edit slot that could not be read is not overwritten until it '
        'is read', () async {
      store('!a', _edit('stored edit', r'$e'));
      backend.failEditLoads = true;
      final attachment = attach('!a');
      final drafts = attachment.controller;
      await drafts.loaded;
      drafts.startEdit(_edit('other', r'$other'));
      await drafts.flush();
      expect(backend.edit('!a', null), _edit('stored edit', r'$e'));

      backend.failEditLoads = false;
      await attachment.detach();
      expect(backend.edit('!a', null), _edit('other', r'$other'));
    });

    test('a write that reached storage before signing out is not '
        'retried', () async {
      final drafts = await loaded('!a');
      backend
        ..saveGate = Completer()
        ..failSaves = true;
      drafts.updateShown(const ComposerDraft(plainText: 'typed'));
      final flushing = drafts.flush();
      await pumpEventQueue();
      registry.clear();

      backend.saveGate!.complete();
      await flushing;
      backend
        ..saveGate = null
        ..failSaves = false;
      await drafts.flush();
      await registry.flushAll();
      expect(backend.log.where((e) => e.startsWith('save')), hasLength(1));
      expect(backend.drafts, isEmpty);
    });

    test(
      'a load and a send that end after signing out write nothing',
      () async {
        store('!a', const ComposerDraft(plainText: 'old account'));
        backend.loadGate = Completer();
        final drafts = attach('!a').controller;
        drafts.updateShown(const ComposerDraft(plainText: 'typed'));
        final send = drafts.beginSend();
        registry.clear();

        backend.loadGate!.complete();
        await drafts.loaded;
        send.failed();
        await pumpEventQueue();
        expect(backend.log.where((e) => e.startsWith('save')), isEmpty);
        expect(drafts.message.isEmpty, isTrue);
      },
    );
  });

  group('clear', () {
    test('hands what the debounce held back to the account it was typed '
        'in', () async {
      final drafts = await loaded('!a:localhost');
      drafts.updateShown(const ComposerDraft(plainText: 'typed last'));
      backend.accountId = null;

      await registry.clear();

      final kept = backend.kept['@me:localhost']!.single;
      expect(kept.roomId, '!a:localhost');
      expect(kept.threadRootEventId, isNull);
      expect(kept.slot, ComposerDraftSlot.message);
      expect(kept.draft.plainText, 'typed last');
      expect(backend.message('!a:localhost', null), isNull);
    });

    test('hands over what failed to be written as the account '
        'ended', () async {
      final drafts = await loaded('!a:localhost', r'$thread');
      backend.failSaves = true;
      drafts.updateShown(const ComposerDraft(plainText: 'in the thread'));
      await drafts.flush();

      await registry.clear();

      final kept = backend.kept['@me:localhost']!.single;
      expect(kept.threadRootEventId, r'$thread');
      expect(kept.draft.plainText, 'in the thread');
    });

    test('hands over a message cleared before it was stored', () async {
      backend.drafts[('!a:localhost', null, ComposerDraftSlot.message)] =
          const ComposerDraft(plainText: 'stored');
      final drafts = await loaded('!a:localhost');
      drafts.updateShown(ComposerDraft.empty);

      await registry.clear();

      expect(backend.kept['@me:localhost']!.single.draft.isEmpty, isTrue);
    });

    test('hands over nothing that is stored already', () async {
      final drafts = await loaded('!a:localhost');
      drafts.updateShown(const ComposerDraft(plainText: 'stored'));
      await drafts.flush();

      await registry.clear();

      expect(backend.kept, isEmpty);
    });

    test('leaves a slot alone whose stored draft could not be read', () async {
      backend.failLoads = true;
      final drafts = await loaded('!a:localhost');
      drafts.updateShown(const ComposerDraft(plainText: 'typed'));

      await registry.clear();

      expect(backend.kept, isEmpty);
    });
  });

  group('appendToMessage', () {
    test('adds to a stored message and keeps what it replies to', () async {
      final backend = _MemoryBackend();
      backend.drafts[(
        '!a:localhost',
        null,
        ComposerDraftSlot.message,
      )] = const ComposerDraft(
        plainText: 'already typed',
        target: ComposerDraftTarget.reply(r'$earlier'),
      );
      final registry = ComposerDraftRegistry(backend);

      await registry.appendToMessage(
        '!a:localhost',
        null,
        const ComposerDraft(plainText: 'quoted', htmlText: '<b>quoted</b>'),
      );

      final stored = backend.message('!a:localhost', null);
      expect(stored?.plainText, 'already typed\nquoted');
      expect(stored?.htmlText, 'already typed<br><b>quoted</b>');
      expect(stored?.target, const ComposerDraftTarget.reply(r'$earlier'));
    });

    test('shows the addition in a composer that is open', () async {
      final backend = _MemoryBackend();
      final registry = ComposerDraftRegistry(backend);
      final attachment = registry.attach('!a:localhost', null);
      await attachment.controller.loaded;
      attachment.controller.updateShown(
        const ComposerDraft(plainText: 'typing'),
      );

      await registry.appendToMessage(
        '!a:localhost',
        null,
        const ComposerDraft(plainText: 'quoted'),
      );

      expect(attachment.controller.shown.plainText, 'typing\nquoted');
      expect(
        backend.message('!a:localhost', null)?.plainText,
        'typing\nquoted',
      );
      await attachment.detach();
    });

    group('a private reply quote', () {
      const roomId = '!dm:localhost';
      final source = MatrixRoomLink(
        '!group:localhost',
        eventId: r'$quoted',
        via: const ['localhost'],
      );
      ComposerDraft quoteOf(MatrixRoomLink event) => composerDraftOf(
        privateReplyQuote(
          header: 'Erin wrote in Lounge:',
          permalink: event.toMatrixToUrl(),
          content: FormattedText('*hello*'),
        ),
      );

      test('is added once to a message already being written', () async {
        final backend = _MemoryBackend();
        backend.drafts[(roomId, null, ComposerDraftSlot.message)] =
            const ComposerDraft(plainText: 'already typed');
        final registry = ComposerDraftRegistry(backend);

        for (var i = 0; i < 2; i++) {
          await registry.appendToMessage(
            roomId,
            null,
            quoteOf(source),
            quotedEvent: source,
          );
        }

        expect(
          backend.message(roomId, null)?.plainText,
          'already typed\nErin wrote in Lounge:\n*hello*\n',
        );
      });

      test('of another message is added after the first one', () async {
        final backend = _MemoryBackend();
        final registry = ComposerDraftRegistry(backend);
        final other = MatrixRoomLink('!group:localhost', eventId: r'$other');

        await registry.appendToMessage(
          roomId,
          null,
          quoteOf(source),
          quotedEvent: source,
        );
        await registry.appendToMessage(
          roomId,
          null,
          quoteOf(other),
          quotedEvent: other,
        );

        expect(
          backend.message(roomId, null)?.plainText,
          'Erin wrote in Lounge:\n*hello*\n\nErin wrote in Lounge:\n*hello*\n',
        );
      });

      test(
        'is added when the message only links to the quoted event',
        () async {
          final backend = _MemoryBackend();
          backend.drafts[(
            roomId,
            null,
            ComposerDraftSlot.message,
          )] = ComposerDraft(
            plainText: 'look',
            htmlText: '<a href="${source.toMatrixToUrl()}">look</a>',
          );
          final registry = ComposerDraftRegistry(backend);

          await registry.appendToMessage(
            roomId,
            null,
            quoteOf(source),
            quotedEvent: source,
          );

          expect(
            backend.message(roomId, null)?.plainText,
            'look\nErin wrote in Lounge:\n*hello*\n',
          );
        },
      );

      test('is shown over a stored edit, which stays pending', () async {
        final backend = _MemoryBackend();
        backend.drafts[(roomId, null, ComposerDraftSlot.edit)] = _edit(
          'fixed',
          r'$mine',
        );
        final registry = ComposerDraftRegistry(backend);

        await registry.appendToMessage(
          roomId,
          null,
          quoteOf(source),
          quotedEvent: source,
        );
        final attachment = registry.attach(roomId, null);
        final drafts = attachment.controller;
        await drafts.loaded;

        expect(drafts.isEditing, isFalse);
        expect(drafts.hasPendingEdit, isTrue);
        expect(drafts.shown.plainText, 'Erin wrote in Lounge:\n*hello*\n');
        expect(backend.edit(roomId, null), _edit('fixed', r'$mine'));

        final send = drafts.beginSend();
        expect(send.draft.slot, ComposerDraftSlot.message);
        send.succeeded();
        await drafts.flush();
        expect(drafts.hasPendingEdit, isTrue);
        drafts.resumeEdit();
        expect(drafts.shown, _edit('fixed', r'$mine'));
        await attachment.detach();

        final reopened = registry.attach(roomId, null);
        await reopened.controller.loaded;
        expect(reopened.controller.isEditing, isTrue);
        await reopened.detach();
      });

      test(
        'leaves an open composer that shows an edit for the message',
        () async {
          final backend = _MemoryBackend();
          final registry = ComposerDraftRegistry(backend);
          final attachment = registry.attach(roomId, null);
          final drafts = attachment.controller;
          await drafts.loaded;
          drafts.startEdit(_edit('fixed', r'$mine'));

          await registry.appendToMessage(
            roomId,
            null,
            quoteOf(source),
            quotedEvent: source,
          );

          expect(drafts.isEditing, isFalse);
          expect(drafts.hasPendingEdit, isTrue);
          expect(drafts.shown.plainText, 'Erin wrote in Lounge:\n*hello*\n');
          await attachment.detach();
        },
      );
    });
  });
}
