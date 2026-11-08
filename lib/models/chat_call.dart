import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/json.dart';

/// How a call went for the user. Mirrors `ChatCallOutcomeData` in
/// `native/meteor-dto/src/messages.rs`.
enum ChatCallOutcome {
  /// The user was in it with someone, or nobody asked anyone in.
  ended,

  /// It rang for the user, who never joined nor declined it.
  missed,

  /// The user declined it.
  declined,

  /// The user called and the others declined.
  declinedByOthers,

  /// The user called and nobody else came or declined.
  noAnswer,
}

/// Someone in a call, or who declined it. Mirrors `ChatCallParticipantData`.
class ChatCallParticipant {
  final String userId;
  final String name;
  final String? avatarUrl;
  final bool isMe;

  const ChatCallParticipant({
    required this.userId,
    required this.name,
    this.avatarUrl,
    this.isMe = false,
  });

  factory ChatCallParticipant.fromJson(JsonMap json) => ChatCallParticipant(
    userId: json.string('userId'),
    name: json.string('name'),
    avatarUrl: json.stringOrNull('avatarUrl'),
    isMe: json.boolean('isMe'),
  );
}

/// One call of a room as its timeline item tells it, drawn from the
/// memberships, notifications and declines of the call. Mirrors
/// `ChatCallData`.
class ChatCall {
  final CallIntent? intent;
  final ChatCallOutcome outcome;

  /// The user started it.
  final bool isOutgoing;

  /// Nobody left it last and no later call followed: whether it still goes
  /// on is up to the room's live [CallSession].
  final bool isOpen;
  final DateTime startedAt;

  /// When the last member left; null while it may go on, and for a call
  /// whose members ran out without leaving.
  final DateTime? endedAt;

  /// In the order they first joined.
  final List<ChatCallParticipant> participants;

  /// The others who declined it.
  final List<ChatCallParticipant> decliners;

  const ChatCall({
    this.intent,
    required this.outcome,
    this.isOutgoing = false,
    this.isOpen = false,
    required this.startedAt,
    this.endedAt,
    this.participants = const [],
    this.decliners = const [],
  });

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

  factory ChatCall.fromJson(JsonMap json) {
    final intent = json.stringOrNull('intent');
    final endedAt = json.integerOrNull('endedAtMillis');
    return ChatCall(
      intent: intent == null ? null : enumFromJson(CallIntent.values, intent),
      outcome: enumFromJson(ChatCallOutcome.values, json.string('outcome')),
      isOutgoing: json.boolean('isOutgoing'),
      isOpen: json.boolean('isOpen'),
      startedAt: DateTime.fromMillisecondsSinceEpoch(
        json.integer('startedAtMillis'),
      ),
      endedAt: endedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(endedAt),
      participants: json.list('participants', ChatCallParticipant.fromJson),
      decliners: json.list('decliners', ChatCallParticipant.fromJson),
    );
  }
}
