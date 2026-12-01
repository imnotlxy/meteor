import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart'
    show ChatCall, ChatCallOutcome, ChatCallParticipant;

/// What the user interface asks of a [ChatCall].
extension ChatCallReading on ChatCall {
  bool get isVideo => intent == CallIntent.video;

  Duration? get duration => endedAt?.difference(startedAt);

  /// The `kind` of the call strings.
  String get kind => isVideo ? 'video' : 'voice';

  /// The title of the call, while it goes on when [isOngoing], which only
  /// the room's live call can tell.
  String describe(AppLocalizations l10n, {bool isOngoing = false}) {
    if (isOngoing) return l10n.callTileOngoing(kind);
    return switch (outcome) {
      ChatCallOutcome.ended => l10n.messagePreviewCall(kind),
      ChatCallOutcome.missed => l10n.callTileMissed(kind),
      ChatCallOutcome.declined => l10n.callTileDeclined(kind),
      ChatCallOutcome.declinedByOthers => l10n.callTileDeclinedByOthers(kind),
      ChatCallOutcome.noAnswer => l10n.callTileNoAnswer(kind),
    };
  }
}
