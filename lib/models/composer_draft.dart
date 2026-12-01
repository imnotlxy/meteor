import 'package:meta/meta.dart';
import 'package:meteor/models/json.dart';
import 'package:meteor/models/generated/drafts.g.dart';

export 'package:meteor/models/generated/drafts.g.dart' show ComposerDraft;

export 'package:meteor/models/generated/commands_session.g.dart'
    show LeftComposerDraft;
export 'package:meteor/models/generated/drafts.g.dart' show ComposerDraftSlot;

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

/// What the user interface asks of a [ComposerDraft].
extension ComposerDraftReading on ComposerDraft {
  /// Empty drafts are removed from storage instead of being saved.
  bool get isEmpty => plainText.trim().isEmpty;

  ComposerDraftSlot get slot => target?.kind == ComposerDraftTargetKind.edit
      ? ComposerDraftSlot.edit
      : ComposerDraftSlot.message;
}
