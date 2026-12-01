import 'package:meteor/models/chat_message.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/models/generated/messages.g.dart';

export 'package:meteor/models/generated/messages.g.dart'
    show PinnedMessage, PinnedMessages;

/// What the user interface asks of a [PinnedMessages].
extension PinnedMessagesReading on PinnedMessages {
  /// Element and the pinned messages page list the most recent pin first.
  List<PinnedMessage> get newestFirst => messages.reversed.toList();

  /// Short text for a pin in the banner and the pinned messages page.
  String previewTextOf(PinnedMessage pinned, AppLocalizations l10n) {
    final message = pinned.message;
    if (message != null) {
      return message.previewText(l10n);
    }
    if (pinned.isRedacted) {
      return l10n.pinnedMessageDeleted;
    }
    return isLoading
        ? l10n.pinnedMessageLoading
        : l10n.pinnedMessageUnavailable;
  }
}
