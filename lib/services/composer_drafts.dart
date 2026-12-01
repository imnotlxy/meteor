/// Persistence of unsent composer content per room and thread.
///
/// Drafts live in the account's Rust state store
/// (`native/meteor-matrix/src/send/drafts.rs`), so they survive restarts and
/// never leak into another account.
/// Each room and thread has two of them (see [ComposerDraftSlot]): the
/// message being written and an uncommitted edit.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:meteor/models/composer_draft.dart';
import 'package:meteor/services/formatting/formatted_text.dart';
import 'package:meteor/services/formatting/html_import.dart';
import 'package:meteor/services/formatting/message_composer.dart';
import 'package:meteor/services/formatting/message_html.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/permalinks/matrix_link.dart';

/// Captures the composer as a draft. Formatting, mentions and emoticons are
/// kept as the HTML a sent message would carry, without interpreting
/// Markdown, so restoring gives back exactly what was typed.
ComposerDraft composerDraftOf(
  FormattedText text, {
  Iterable<MentionTarget> mentions = const [],
  Map<String, String> emoticonUrlsByShortcode = const {},
  ComposerDraftTarget? target,
}) {
  if (text.text.trim().isEmpty) {
    // Kept so that an edit with nothing typed still belongs to the edit slot.
    return target == null
        ? ComposerDraft.empty
        : ComposerDraft(plainText: '', target: target);
  }
  final composed = composeMessage(
    text,
    mentions: mentions,
    emoticonUrlsByShortcode: emoticonUrlsByShortcode,
    marksLiteralQuotes: true,
  );
  return ComposerDraft(
    plainText: text.text,
    htmlText: composed.formattedBody,
    target: target,
  );
}

/// The editable content of [draft]; falls back to the plain text when its
/// HTML cannot be imported.
ImportedMessage composerContentOf(ComposerDraft draft) {
  final (message: imported, :images) = importHtml(draft.htmlText);
  if (imported == null) {
    return ImportedMessage(
      text: FormattedText(draft.plainText),
      mentions: const [],
      images: images,
    );
  }
  // HTML has no trailing line breaks, but the empty line below a quote is
  // where the answer goes; without it typing would continue the quote.
  final plain = draft.plainText;
  final trailingBreaks = plain.length - plain.trimRight().length;
  final lineBreaks = plain
      .substring(plain.length - trailingBreaks)
      .replaceAll(RegExp('[^\n]'), '');
  if (lineBreaks.isEmpty || imported.text.text.endsWith('\n')) {
    return imported;
  }
  return ImportedMessage(
    text: FormattedText(
      '${imported.text.text}$lineBreaks',
      imported.text.spans,
    ),
    mentions: imported.mentions,
    images: imported.images,
  );
}

/// Where drafts are actually read and written; replaced in tests.
abstract interface class ComposerDraftBackend {
  Future<ComposerDraft?> load(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
  );

  /// Stores [draft], or removes the stored one when it is empty.
  Future<void> save(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
    ComposerDraft draft,
  );

  /// The account whose drafts are read and written now, `null` while there
  /// is none.
  String? get accountId;

  /// Stores [drafts] in [accountId], which has left the front.
  Future<void> keep(String accountId, List<LeftComposerDraft> drafts);
}

class _HubComposerDraftBackend implements ComposerDraftBackend {
  const _HubComposerDraftBackend();

  @override
  Future<ComposerDraft?> load(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
  ) =>
      Hub.loadComposerDraft(roomId, slot, threadRootEventId: threadRootEventId);

  @override
  Future<void> save(
    String roomId,
    String? threadRootEventId,
    ComposerDraftSlot slot,
    ComposerDraft draft,
  ) => Hub.saveComposerDraft(
    roomId,
    slot,
    draft,
    threadRootEventId: threadRootEventId,
  );

  @override
  String? get accountId => Hub.accountId;

  @override
  Future<void> keep(String accountId, List<LeftComposerDraft> drafts) =>
      Hub.keepComposerDrafts(accountId, drafts);
}

/// [unsent] followed by [current] on a new line; [current]'s reply or edit
/// target wins, since it is what the composer shows.
ComposerDraft mergeComposerDrafts(ComposerDraft unsent, ComposerDraft current) {
  if (current == unsent) return unsent;
  if (current.isEmpty) {
    return ComposerDraft(
      plainText: unsent.plainText,
      htmlText: unsent.htmlText,
      target: current.target ?? unsent.target,
    );
  }
  if (unsent.isEmpty) return current;
  final hasHtml = unsent.htmlText != null || current.htmlText != null;
  return ComposerDraft(
    plainText: '${unsent.plainText}\n${current.plainText}',
    htmlText: hasHtml ? '${_htmlOf(unsent)}<br>${_htmlOf(current)}' : null,
    target: current.target ?? unsent.target,
  );
}

String _htmlOf(ComposerDraft draft) =>
    draft.htmlText ??
    const HtmlEscape(HtmlEscapeMode.element)
        .convert(draft.plainText)
        .replaceAll('\n', '<br>');

typedef _DraftLocation = (String roomId, String? threadRootEventId);

/// The draft controllers of the signed-in account, one per room or thread.
///
/// A controller outlives the chat pages that show it, so that what is typed,
/// sends still in flight and queued writes do not depend on a page staying
/// open. It is dropped once nothing is attached, sending or left to write.
class ComposerDraftRegistry {
  ComposerDraftRegistry(
    this._backend, {
    this.debounce = const Duration(milliseconds: 500),
  });

  static final ComposerDraftRegistry instance = ComposerDraftRegistry(
    const _HubComposerDraftBackend(),
  );

  final ComposerDraftBackend _backend;

  /// How long typing has to pause before the drafts are written. Scenarios
  /// lengthen it to hold back what was typed for as long as they need.
  @visibleForTesting
  Duration debounce;
  final Map<_DraftLocation, ComposerDraftController> _controllers = {};

  /// Where something was just added to the message, so that the next
  /// composer shows it rather than a stored edit.
  final Set<_DraftLocation> _showMessageNext = {};

  /// Shows the drafts of a room or thread in a composer until
  /// [ComposerDraftAttachment.detach]; they start loading on first use. [isComposerBusy] tells whether the
  /// composer is in use beyond its text, e.g. by a voice recording, so that a
  /// failed edit does not take it over.
  ComposerDraftAttachment attach(
    String roomId,
    String? threadRootEventId, {
    bool Function()? isComposerBusy,
  }) {
    final location = (roomId, threadRootEventId);
    final showsMessageFirst = _showMessageNext.remove(location);
    final controller = _controllers.putIfAbsent(
      location,
      () => ComposerDraftController._(
        this,
        roomId,
        threadRootEventId,
        showsMessageFirst: showsMessageFirst,
      ),
    );
    final attachment = ComposerDraftAttachment._(controller, isComposerBusy);
    controller._attachments.add(attachment);
    return attachment;
  }

  /// Adds [addition] on a new line after the message being written in a room
  /// or thread, whether or not a composer shows it, e.g. a quote to answer
  /// there; resolves once it is stored. See
  /// [ComposerDraftController.appendToMessage] for [quotedEvent]. The next
  /// composer opened there shows the message, even over a stored edit.
  Future<void> appendToMessage(
    String roomId,
    String? threadRootEventId,
    ComposerDraft addition, {
    MatrixRoomLink? quotedEvent,
  }) async {
    final attachment = attach(roomId, threadRootEventId);
    try {
      await attachment.controller.loaded;
      attachment.controller.appendToMessage(addition, quotedEvent: quotedEvent);
      _showMessageNext.add((roomId, threadRootEventId));
    } finally {
      await attachment.detach();
    }
  }

  /// Writes every pending change; resolves once all of them are stored.
  Future<void> flushAll() => Future.wait([
    for (final controller in _controllers.values.toList()) controller.flush(),
  ]);

  /// Forgets all drafts in memory once their account has left the front;
  /// nothing of it is written here any more. Dart only hears of that once the
  /// account is gone, as when the server ended its session, so what the
  /// debounce still held back, or what failed to be written meanwhile, goes
  /// to the account with [ComposerDraftBackend.keep]. Resolves once it has.
  Future<void> clear() {
    final controllers = _controllers.values.toList();
    for (final controller in controllers) {
      controller._close();
    }
    _controllers.clear();
    return _handOver(controllers);
  }

  Future<void> _handOver(List<ComposerDraftController> controllers) async {
    final unstoredByAccount = <String, List<LeftComposerDraft>>{};
    for (final controller in controllers) {
      final accountId = controller._accountId;
      if (accountId == null) continue;
      // A write already on its way either stored its draft or left it
      // unstored for this.
      await controller._tail;
      unstoredByAccount
          .putIfAbsent(accountId, () => [])
          .addAll(controller._unstored());
    }
    for (final MapEntry(key: accountId, value: drafts)
        in unstoredByAccount.entries) {
      if (drafts.isEmpty) continue;
      try {
        await _backend.keep(accountId, drafts);
      } catch (error) {
        debugPrint('Failed to keep the composer drafts: $error');
      }
    }
  }

  void _release(ComposerDraftController controller) {
    final location = controller._location;
    if (identical(_controllers[location], controller)) {
      _controllers.remove(location);
      controller._close();
    }
  }
}

/// A composer showing the drafts of [controller].
class ComposerDraftAttachment {
  ComposerDraftAttachment._(this.controller, this._isComposerBusy);

  final ComposerDraftController controller;
  final bool Function()? _isComposerBusy;
  bool _isDetached = false;

  /// Stops showing the drafts; resolves once everything typed so far is
  /// stored.
  Future<void> detach() {
    if (_isDetached) return controller._tail;
    _isDetached = true;
    controller._attachments.remove(this);
    return controller.flush();
  }
}

/// Both draft slots of one room or thread, as held in memory.
///
/// The controller is the only source of truth: composers report every change
/// to it and show what it holds, sends report their outcome to it, and it
/// writes the slots to storage through one serial queue. Its memory leads and
/// storage follows, so a write that failed is simply made again by the next
/// one, clears and cancels included.
///
/// While an edit is shown ([isEditing]), the message slot keeps the message
/// that was set aside for it. An edit that is not shown is pending: it waits
/// behind a banner until resumed.
class ComposerDraftController extends ChangeNotifier {
  ComposerDraftController._(
    this._registry,
    this.roomId,
    this.threadRootEventId, {
    this._showsMessageFirst = false,
  }) : _accountId = _registry._backend.accountId {
    _tail = _load();
  }

  final String? _accountId;

  /// Whether a stored edit waits behind the message instead of being shown.
  final bool _showsMessageFirst;

  final ComposerDraftRegistry _registry;
  final String roomId;
  final String? threadRootEventId;

  ComposerDraft _message = ComposerDraft.empty;
  ComposerDraft _edit = ComposerDraft.empty;
  bool _isEditing = false;
  bool _isLoaded = false;
  final Completer<void> _loaded = Completer();

  /// Slots changed while their stored drafts were not known; see
  /// [_applyStored].
  final Set<ComposerDraftSlot> _touched = {};

  /// The edit as it was picked while the stored edit was not known, which
  /// tells picking a message apart from changing its edit.
  ComposerDraft? _pickedEdit;

  /// What storage holds per slot, or null while that is unknown.
  final Map<ComposerDraftSlot, ComposerDraft?> _stored = {};

  final List<ComposerDraftSend> _sending = [];

  /// The latest edit sent per edited event, so that an older edit failing
  /// late never replaces a newer one.
  final Map<String, int> _lastEditSendByEventId = {};
  int _lastSendSequence = 0;

  final List<ComposerDraftAttachment> _attachments = [];
  late Future<void> _tail;
  Future<void>? _queuedWrite;
  Timer? _debounceTimer;
  bool _isClosed = false;

  _DraftLocation get _location => (roomId, threadRootEventId);

  /// The message slot: new message or reply.
  ComposerDraft get message => _message;

  /// The edit slot; its target is null when there is no edit.
  ComposerDraft get edit => _edit;

  bool get isEditing => _isEditing;

  /// What the composer shows.
  ComposerDraft get shown => _isEditing ? _edit : _message;

  /// An uncommitted edit waiting while another message is being written.
  bool get hasPendingEdit => !_isEditing && _edit.target != null;

  bool get isLoaded => _isLoaded;

  /// Resolves once the stored drafts have been read, even when that failed.
  Future<void> get loaded => _loaded.future;

  bool get _isComposerBusy => _attachments.any(
    (attachment) => attachment._isComposerBusy?.call() ?? false,
  );

  /// Takes what the composer shows after the user changed it.
  void updateShown(ComposerDraft draft) {
    assert((draft.slot == ComposerDraftSlot.edit) == _isEditing);
    if (_isEditing) {
      if (draft == _edit) return;
      _edit = draft;
    } else {
      if (draft == _message) return;
      _message = draft;
    }
    _changed(_isEditing ? ComposerDraftSlot.edit : ComposerDraftSlot.message);
  }

  /// Adds [addition] on a new line after the message being written, which
  /// keeps the message it replies to, and shows that message; an edit shown
  /// so far waits as pending. With [quotedEvent], [addition] quotes that
  /// event and is left out when the message already quotes it.
  void appendToMessage(ComposerDraft addition, {MatrixRoomLink? quotedEvent}) {
    assert(addition.target == null);
    final quotesAlready =
        quotedEvent != null && _quotesEvent(_message, quotedEvent);
    if (!addition.isEmpty && !quotesAlready) {
      final merged = mergeComposerDrafts(_message, addition);
      _message = ComposerDraft(
        plainText: merged.plainText,
        htmlText: merged.htmlText,
        target: _message.target,
      );
    } else if (!_isEditing) {
      return;
    }
    _isEditing = false;
    _changed(ComposerDraftSlot.message, writeNow: true);
  }

  static bool _quotesEvent(ComposerDraft draft, MatrixRoomLink event) {
    final text = importFormattedBody(draft.htmlText)?.text;
    if (text == null) return false;
    final literalQuotes = text
        .spansOf(TextFormat.quote)
        .where((quote) => quote.isLiteral)
        .toList();
    return text.spansOf(TextFormat.link).any((link) {
      final target = MatrixLink.tryParse(link.url ?? '');
      return target is MatrixRoomLink &&
          target.roomIdOrAlias == event.roomIdOrAlias &&
          target.eventId == event.eventId &&
          literalQuotes.any(
            (quote) => quote.start <= link.start && link.end <= quote.end,
          );
    });
  }

  /// Shows [edit] in place of the message being written. An uncommitted edit
  /// of the same message is continued instead; one of another message is
  /// replaced, as there is only one edit slot.
  void startEdit(ComposerDraft edit) {
    assert(edit.slot == ComposerDraftSlot.edit);
    if (_edit.target != edit.target) {
      _edit = edit;
      if (_stored[ComposerDraftSlot.edit] == null) _pickedEdit = edit;
    }
    _isEditing = true;
    _changed(ComposerDraftSlot.edit, writeNow: true);
  }

  /// Shows the message being written; the edit shown so far waits as
  /// pending.
  void setEditAside() {
    if (!_isEditing) return;
    _isEditing = false;
    _changed(ComposerDraftSlot.message, writeNow: true);
  }

  /// Shows the pending edit.
  void resumeEdit() {
    if (!hasPendingEdit) return;
    _isEditing = true;
    notifyListeners();
  }

  /// Discards the edit and shows the message that was set aside for it.
  void closeEdit() {
    if (_edit.target == null && !_isEditing) return;
    _edit = ComposerDraft.empty;
    _isEditing = false;
    _changed(ComposerDraftSlot.edit, writeNow: true);
  }

  /// Takes what the composer shows out of its slot to send it. The content
  /// stays stored until the send [ComposerDraftSend.succeeded].
  ComposerDraftSend beginSend() {
    final draft = shown;
    final send = ComposerDraftSend._(this, draft, ++_lastSendSequence);
    _sending.add(send);
    final slot = draft.slot;
    switch (slot) {
      case ComposerDraftSlot.message:
        _message = ComposerDraft.empty;
      case ComposerDraftSlot.edit:
        _lastEditSendByEventId[draft.target!.eventId] = send._sequence;
        _edit = ComposerDraft.empty;
        _isEditing = false;
    }
    _changed(slot, writeNow: true);
    return send;
  }

  /// Writes every pending change; resolves once they and all earlier writes
  /// are done, which includes loading.
  Future<void> flush() {
    if (_isClosed) return Future.value();
    _debounceTimer?.cancel();
    _debounceTimer = null;
    return _queuedWrite ??= _enqueue(() {
      _queuedWrite = null;
      return _write();
    });
  }

  void _changed(ComposerDraftSlot slot, {bool writeNow = false}) {
    if (_isClosed) return;
    _modified(slot);
    notifyListeners();
    if (writeNow) {
      unawaited(flush());
    } else {
      _debounceTimer?.cancel();
      _debounceTimer = Timer(_registry.debounce, () => unawaited(flush()));
    }
  }

  void _modified(ComposerDraftSlot slot) {
    if (_stored[slot] == null) _touched.add(slot);
  }

  Future<void> _load() async {
    final stored = {
      for (final slot in ComposerDraftSlot.values) slot: await _read(slot),
    };
    if (_isClosed) {
      _loaded.complete();
      return;
    }
    for (final slot in ComposerDraftSlot.values) {
      if (stored[slot] case final draft?) _applyStored(slot, draft);
    }
    _isLoaded = true;
    _loaded.complete();
    notifyListeners();
    if (ComposerDraftSlot.values.any(_needsWrite)) unawaited(flush());
  }

  /// The stored draft of [slot], empty when there is none, or null when it
  /// could not be read.
  Future<ComposerDraft?> _read(ComposerDraftSlot slot) async {
    try {
      return await _registry._backend.load(roomId, threadRootEventId, slot) ??
          ComposerDraft.empty;
    } catch (error) {
      debugPrint('Failed to load the composer draft: $error');
      return null;
    }
  }

  /// Everything done to [slot] before its stored draft was known was done
  /// without seeing it, so none of it can mean to discard it: a stored
  /// message goes in front of what has been typed since. A stored edit is
  /// continued when its message was only picked again, and kept with the
  /// message when that edit was changed meanwhile; picking another message or
  /// cancelling replaces it, as it would have anyway.
  void _applyStored(ComposerDraftSlot slot, ComposerDraft stored) {
    _stored[slot] = stored;
    switch (slot) {
      case ComposerDraftSlot.message:
        _message = mergeComposerDrafts(stored, _message);
      case ComposerDraftSlot.edit:
        final picked = _pickedEdit;
        _pickedEdit = null;
        if (stored.target == null) return;
        if (!_touched.contains(ComposerDraftSlot.edit)) {
          _edit = stored;
          _isEditing =
              !_showsMessageFirst &&
              !_touched.contains(ComposerDraftSlot.message) &&
              !_isComposerBusy;
        } else if (_edit.target == stored.target && _edit != stored) {
          if (_isEditing && _edit == picked) {
            _edit = stored;
          } else {
            _keepWithMessage(stored);
          }
        }
    }
  }

  /// Puts the text of [edit] in front of the message being written, so that
  /// it is neither dropped nor replaces another edit.
  void _keepWithMessage(ComposerDraft edit) {
    _message = mergeComposerDrafts(
      ComposerDraft(plainText: edit.plainText, htmlText: edit.htmlText),
      _message,
    );
    _modified(ComposerDraftSlot.message);
  }

  /// What a slot should hold in storage: its content, but also what is being
  /// sent from it, so that leaving or quitting meanwhile loses nothing.
  ComposerDraft _desired(ComposerDraftSlot slot) {
    switch (slot) {
      case ComposerDraftSlot.message:
        var desired = _message;
        for (final send in _sending.reversed) {
          if (send.draft.slot == ComposerDraftSlot.message) {
            desired = mergeComposerDrafts(send.draft, desired);
          }
        }
        return desired;
      case ComposerDraftSlot.edit:
        if (_edit.target != null) return _edit;
        return _sending.reversed
                .where((send) => send.draft.slot == ComposerDraftSlot.edit)
                .firstOrNull
                ?.draft ??
            ComposerDraft.empty;
    }
  }

  bool _needsWrite(ComposerDraftSlot slot) {
    final stored = _stored[slot];
    // Unknown storage is only overwritten by what the user did.
    if (stored == null) return _touched.contains(slot);
    final desired = _desired(slot);
    return !(desired == stored || (desired.isEmpty && stored.isEmpty));
  }

  /// What storage lacks of the slots whose stored drafts are known. One that
  /// could not be read stays as it is, as [_write] would leave it.
  List<LeftComposerDraft> _unstored() => [
    for (final slot in ComposerDraftSlot.values)
      if (_stored[slot] != null && _needsWrite(slot))
        LeftComposerDraft(
          roomId: roomId,
          threadRootEventId: threadRootEventId,
          slot: slot,
          draft: _desired(slot),
        ),
  ];

  /// A slot whose stored draft could not be read is read again before it is
  /// written, and not written while that keeps failing. The edit slot goes
  /// first, as reading it may add to the message slot.
  Future<void> _write() async {
    for (final slot in [ComposerDraftSlot.edit, ComposerDraftSlot.message]) {
      if (_isClosed || !_needsWrite(slot)) continue;
      if (_stored[slot] == null) {
        final stored = await _read(slot);
        if (_isClosed || stored == null) continue;
        _applyStored(slot, stored);
        notifyListeners();
        if (!_needsWrite(slot)) continue;
      }
      final desired = _desired(slot);
      try {
        await _registry._backend.save(roomId, threadRootEventId, slot, desired);
        _stored[slot] = desired;
      } catch (error) {
        debugPrint('Failed to save the composer draft: $error');
      }
    }
  }

  void _settle(ComposerDraftSend send, {required bool hasFailed}) {
    if (_isClosed || !_sending.contains(send)) return;
    if (!hasFailed) {
      _sending.remove(send);
      unawaited(flush());
    } else if (_isLoaded) {
      _returnFailed(send);
    } else {
      // Stays in [_sending], and so in storage, until it can be merged with
      // the stored drafts.
      unawaited(loaded.then((_) => _returnFailed(send)));
    }
  }

  void _returnFailed(ComposerDraftSend send) {
    if (_isClosed || !_sending.remove(send)) return;
    _takeBack(send);
    notifyListeners();
    unawaited(flush());
  }

  /// A failed message goes in front of what has been typed since. A failed
  /// edit goes back to the edit slot, unless the same message has been
  /// edited again since, which supersedes it, or another message is being
  /// edited there: then it becomes part of the message being written rather
  /// than replacing that edit or being dropped.
  void _takeBack(ComposerDraftSend send) {
    final unsent = send.draft;
    switch (unsent.slot) {
      case ComposerDraftSlot.message:
        _message = mergeComposerDrafts(unsent, _message);
        _modified(ComposerDraftSlot.message);
      case ComposerDraftSlot.edit:
        final target = unsent.target!;
        if (_lastEditSendByEventId[target.eventId] != send._sequence ||
            _edit.target == target) {
          return;
        }
        if (_edit.target == null) {
          _edit = unsent;
          _isEditing = _message.isEmpty && !_isComposerBusy;
          _modified(ComposerDraftSlot.edit);
        } else {
          _keepWithMessage(unsent);
        }
    }
  }

  Future<void> _enqueue(Future<void> Function() operation) {
    final result = _tail.then((_) => operation());
    final Future<void> tail = result.then<void>(
      (_) {},
      onError: (Object error) => debugPrint('Composer draft queue: $error'),
    );
    _tail = tail;
    unawaited(
      tail.then((_) {
        if (identical(_tail, tail)) _releaseIfIdle();
      }),
    );
    return tail;
  }

  void _releaseIfIdle() {
    if (_isClosed ||
        _attachments.isNotEmpty ||
        _sending.isNotEmpty ||
        _debounceTimer != null ||
        _queuedWrite != null ||
        ComposerDraftSlot.values.any(_needsWrite)) {
      return;
    }
    _registry._release(this);
  }

  void _close() {
    _isClosed = true;
    _debounceTimer?.cancel();
    _debounceTimer = null;
  }
}

/// A message or edit on its way out; report how sending it ended.
class ComposerDraftSend {
  ComposerDraftSend._(this._controller, this.draft, this._sequence);

  final ComposerDraftController _controller;
  final ComposerDraft draft;
  final int _sequence;

  /// The content is queued for sending and no longer needs to be stored.
  void succeeded() => _controller._settle(this, hasFailed: false);

  /// The content was not sent and goes back to the drafts.
  void failed() => _controller._settle(this, hasFailed: true);
}
