import 'package:flutter/foundation.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/chat_message.dart';
import 'package:meteor/pages/chat_room/message_time.dart';

/// Deleted messages that follow one another with nothing between them. The
/// timeline folds such a run into one line that tells how many there are,
/// which the user unfolds to read the note of each.
@immutable
class DeletedRun {
  /// At least two, oldest first.
  final List<ChatMessage> members;

  const DeletedRun(this.members);

  /// What the unfolded state of a message is kept by: its event, which stays
  /// the same in another timeline that holds it.
  static String keyOf(ChatMessage message) => message.eventId ?? message.id;
}

/// What the line over a run says, shown by the row of one of its members.
@immutable
class DeletedRunHeader {
  final int count;
  final bool isExpanded;

  /// Set when the user deleted all of them.
  final bool isDeletedByMe;

  /// Set when one other person deleted all of them.
  final String? deletedByName;

  const DeletedRunHeader({
    required this.count,
    required this.isExpanded,
    this.isDeletedByMe = false,
    this.deletedByName,
  });

  String label(AppLocalizations l10n) {
    if (isDeletedByMe) {
      return l10n.deletedMessagesRunByYou(count);
    }
    return switch (deletedByName) {
      final name? => l10n.deletedMessagesRunBy(count, name),
      null => l10n.deletedMessagesRun(count),
    };
  }

  @override
  bool operator ==(Object other) =>
      other is DeletedRunHeader &&
      other.count == count &&
      other.isExpanded == isExpanded &&
      other.isDeletedByMe == isDeletedByMe &&
      other.deletedByName == deletedByName;

  @override
  int get hashCode =>
      Object.hash(count, isExpanded, isDeletedByMe, deletedByName);
}

/// The messages a timeline shows once its runs of deleted messages are
/// folded.
@immutable
class FoldedDeletedRuns {
  /// The timeline without the members a folded run hides.
  final List<ChatMessage> shown;

  /// By the id of the message whose row carries the header.
  final Map<String, DeletedRunHeader> headers;

  /// Every run, by the same id.
  final Map<String, DeletedRun> runsByHeaderId;

  /// By the id of each member a folded run hides, the id of the message that
  /// stands for the run.
  final Map<String, String> headerIdByHiddenId;

  const FoldedDeletedRuns({
    required this.shown,
    required this.headers,
    required this.runsByHeaderId,
    this.headerIdByHiddenId = const {},
  });

  static const FoldedDeletedRuns none = FoldedDeletedRuns(
    shown: [],
    headers: {},
    runsByHeaderId: {},
  );

  bool isHidden(ChatMessage message) =>
      headerIdByHiddenId.containsKey(message.id);

  /// The run the row of [headerMessageId] stands for while folded.
  DeletedRun? foldedRunOf(String headerMessageId) =>
      headers[headerMessageId]?.isExpanded == false
      ? runsByHeaderId[headerMessageId]
      : null;
}

/// The runs in [messages]: any message that is not deleted ends one, and so
/// does midnight, as each day's messages follow their own date line. So does
/// one that [isLeaving], such as one still crumbling away, which joins its
/// neighbours only once it is gone.
List<DeletedRun> findDeletedRuns(
  List<ChatMessage> messages, {
  bool Function(ChatMessage message)? isLeaving,
}) {
  final runs = <DeletedRun>[];
  var start = -1;
  void endRunBefore(int end) {
    if (start >= 0 && end - start >= 2) {
      runs.add(DeletedRun(messages.sublist(start, end)));
    }
    start = -1;
  }

  for (var index = 0; index < messages.length; index++) {
    final message = messages[index];
    if (!message.isDeleted || (isLeaving?.call(message) ?? false)) {
      endRunBefore(index);
      continue;
    }
    if (start >= 0 &&
        !isSameLocalDay(messages[index - 1].timestamp, message.timestamp)) {
      endRunBefore(index);
    }
    if (start < 0) {
      start = index;
    }
  }
  endRunBefore(messages.length);
  return runs;
}

/// By the id of each member, those of [runs] with no member in
/// [expandedKeys], in one look at each member.
Map<String, DeletedRun> foldedRunsByMemberId(
  List<DeletedRun> runs,
  Set<String> expandedKeys,
) => {
  for (final run in runs)
    if (!run.members.any(
      (member) => expandedKeys.contains(DeletedRun.keyOf(member)),
    ))
      for (final member in run.members) member.id: run,
};

/// Folds every one of [runs] that has no member in [expandedKeys] (see
/// [DeletedRun.keyOf]) down to its oldest member.
FoldedDeletedRuns foldDeletedRuns(
  List<ChatMessage> messages,
  List<DeletedRun> runs, {
  required Set<String> expandedKeys,
}) {
  if (runs.isEmpty) {
    return FoldedDeletedRuns(
      shown: messages,
      headers: const {},
      runsByHeaderId: const {},
    );
  }
  final headers = <String, DeletedRunHeader>{};
  final runsByHeaderId = <String, DeletedRun>{};
  final headerIdByHiddenId = <String, String>{};
  for (final run in runs) {
    final members = run.members;
    final isExpanded = members.any(
      (member) => expandedKeys.contains(DeletedRun.keyOf(member)),
    );
    final headerMessage = members.first;
    headers[headerMessage.id] = _headerOf(run, isExpanded: isExpanded);
    runsByHeaderId[headerMessage.id] = run;
    if (isExpanded) {
      continue;
    }
    for (final member in members.skip(1)) {
      headerIdByHiddenId[member.id] = headerMessage.id;
    }
  }
  return FoldedDeletedRuns(
    shown: headerIdByHiddenId.isEmpty
        ? messages
        : [
            for (final message in messages)
              if (!headerIdByHiddenId.containsKey(message.id)) message,
          ],
    headers: headers,
    runsByHeaderId: runsByHeaderId,
    headerIdByHiddenId: headerIdByHiddenId,
  );
}

DeletedRunHeader _headerOf(DeletedRun run, {required bool isExpanded}) {
  final first = switch (run.members.first.content) {
    RedactedContent(:final redaction) => redaction,
    _ => null,
  };
  final deleterId = first?.redactedById;
  final hasOneDeleter =
      deleterId != null &&
      run.members.every(
        (member) => switch (member.content) {
          RedactedContent(:final redaction) =>
            redaction.redactedById == deleterId,
          _ => false,
        },
      );
  final isDeletedByMe = hasOneDeleter && first!.isRedactedByMe;
  return DeletedRunHeader(
    count: run.members.length,
    isExpanded: isExpanded,
    isDeletedByMe: isDeletedByMe,
    deletedByName: hasOneDeleter && !isDeletedByMe
        ? first!.redactedByName ?? deleterId
        : null,
  );
}
