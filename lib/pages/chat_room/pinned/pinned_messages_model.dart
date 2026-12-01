import 'package:meteor/models/pinned_messages.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/page_model.dart';

/// What the pinned messages page tells the user of.
enum PinnedMessagesReport { unpinFailed }

/// A room's pinned messages as Rust last reported them, and the unpinning
/// of each. An unpinned message leaves with Rust's next report.
class PinnedMessagesModel extends PageModel<PinnedMessagesReport> {
  PinnedMessagesModel(
    this._hub,
    AccountEventStreams events, {
    required this.roomId,
    required PinnedMessages initial,
  }) : _pinned = initial {
    follow(
      events.pinnedMessages.where((pinned) => pinned.roomId == roomId),
      (pinned) => update(() => _pinned = pinned),
    );
  }

  final AccountCommands _hub;
  final String roomId;

  PinnedMessages get pinned => _pinned;
  PinnedMessages _pinned;

  /// The messages being unpinned, by event ID.
  late final PendingChanges<String> unpinning = pendingChanges();

  Future<void> unpin(String eventId) async {
    final outcome = await unpinning.run(
      eventId,
      () => _hub.unpinMessage(roomId, eventId),
    );
    if (outcome.error case final error?) {
      report(PinnedMessagesReport.unpinFailed, error);
    }
  }
}
