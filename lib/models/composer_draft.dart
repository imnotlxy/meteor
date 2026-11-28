import 'package:meta/meta.dart';
import 'package:meteor/models/json.dart';

/// Which of the two drafts of a room or thread is meant, mirroring
/// `ComposerDraftSlotData` in `native/meteor-dto/src/drafts.rs`.
///
/// As in Telegram, the message being written and an uncommitted edit of an
/// earlier message are kept apart, so editing never replaces the message.
enum ComposerDraftSlot { message, edit }

/// What an unsent draft does besides posting a new message.
enum ComposerDraftTargetKind { reply, edit }

/// The message a draft replies to or edits, kept by event id only; the
/// composer resolves it again when the draft is restored.
@immutable
class ComposerDraftTarget {
  final ComposerDraftTargetKind kind;
  final String eventId;

  const ComposerDraftTarget.reply(this.eventId)
    : kind = ComposerDraftTargetKind.reply;

  const ComposerDraftTarget.edit(this.eventId)
    : kind = ComposerDraftTargetKind.edit;

  static ComposerDraftTarget? fromJson(JsonMap? json) {
    if (json == null) return null;
    final eventId = json.string('eventId');
    return switch (json.string('kind')) {
      'reply' => ComposerDraftTarget.reply(eventId),
      'edit' => ComposerDraftTarget.edit(eventId),
      _ => null,
    };
  }

  JsonMap toJson() => {'kind': kind.name, 'eventId': eventId};

  @override
  bool operator ==(Object other) =>
      other is ComposerDraftTarget &&
      other.kind == kind &&
      other.eventId == eventId;

  @override
  int get hashCode => Object.hash(kind, eventId);
}

/// Unsent composer content of one room or thread, mirroring
/// `ComposerDraftData` in `native/meteor-dto/src/drafts.rs`.
///
/// [plainText] is the composer text as typed; [htmlText] carries its rich
/// formatting, mentions and emoticons in the same HTML a sent message uses.
@immutable
class ComposerDraft {
  final String plainText;
  final String? htmlText;
  final ComposerDraftTarget? target;

  const ComposerDraft({required this.plainText, this.htmlText, this.target});

  static const ComposerDraft empty = ComposerDraft(plainText: '');

  /// Empty drafts are removed from storage instead of being saved.
  bool get isEmpty => plainText.trim().isEmpty;

  ComposerDraftSlot get slot => target?.kind == ComposerDraftTargetKind.edit
      ? ComposerDraftSlot.edit
      : ComposerDraftSlot.message;

  factory ComposerDraft.fromJson(JsonMap json) => ComposerDraft(
    plainText: json.string('plainText'),
    htmlText: json.stringOrNull('htmlText'),
    target: ComposerDraftTarget.fromJson(json.mapOrNull('target')),
  );

  JsonMap toJson() => {
    'plainText': plainText,
    'htmlText': htmlText,
    'target': target?.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is ComposerDraft &&
      other.plainText == plainText &&
      other.htmlText == htmlText &&
      other.target == target;

  @override
  int get hashCode => Object.hash(plainText, htmlText, target);
}

/// A draft its composer had not stored when its account left the front,
/// mirroring `LeftDraftArgs` in `native/hub/src/ffi/commands/session.rs`.
@immutable
class LeftComposerDraft {
  final String roomId;
  final String? threadRootEventId;
  final ComposerDraftSlot slot;
  final ComposerDraft draft;

  const LeftComposerDraft({
    required this.roomId,
    required this.threadRootEventId,
    required this.slot,
    required this.draft,
  });

  JsonMap toJson() => {
    'roomId': roomId,
    'threadRootEventId': threadRootEventId,
    'slot': slot.name,
    'draft': draft.toJson(),
  };
}
