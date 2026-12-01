import 'package:meteor/pages/chat_room/composer/chat_composer.dart';
import 'package:meteor/pages/chat_room/composer/composer_attachments.dart';
import 'package:meteor/pages/chat_room/message_actions/chat_message_actions.dart';
import 'package:meteor/pages/chat_room/message_keys.dart';
import 'package:meteor/pages/chat_room/timeline/chat_timeline.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// What went wrong in a chat room that its user is told of in passing, and
/// how much each needs telling while "Show more error messages" is off.
enum RoomFailure {
  microphonePermissionRequired(ErrorVisibility.essential),
  startRecording(ErrorVisibility.essential),
  recordingTooShort(ErrorVisibility.essential),
  continueRecording(ErrorVisibility.essential),
  sendRecording(ErrorVisibility.visible),
  reaction(ErrorVisibility.visible),
  vote(ErrorVisibility.visible),
  endPoll(ErrorVisibility.visible),
  deleteMessage(ErrorVisibility.visible),
  resendMessage(ErrorVisibility.visible),
  discardMessage(ErrorVisibility.visible),
  addToStickers(ErrorVisibility.essential),
  pinMessage(ErrorVisibility.essential),
  unpinMessage(ErrorVisibility.essential),
  saveImage(ErrorVisibility.essential),
  copyImage(ErrorVisibility.essential),
  createDirectChat(ErrorVisibility.essential),
  copyPermalink(ErrorVisibility.essential),
  reportMessage(ErrorVisibility.essential),
  sendSticker(ErrorVisibility.essential),
  loadPreviousMessages(ErrorVisibility.background),
  loadNewerMessages(ErrorVisibility.background),
  jumpTargetUnavailable(ErrorVisibility.essential),
  openTimeline(ErrorVisibility.background),
  markAsRead(ErrorVisibility.background),
  jumpToDate(ErrorVisibility.essential);

  const RoomFailure(this.visibility);

  final ErrorVisibility visibility;
}

/// What went as asked in a chat room and would otherwise leave no trace.
enum RoomNotice {
  messageCopied,

  /// Tells how many.
  messagesCopied,

  /// Tells how many.
  messagesDeleted,
  addedToStickers,
  permalinkCopied,
  messageReported,
  jumpToDateUnsupported,
}

/// Tells the user of what the parts of a chat room did or failed to do.
/// The parts name what happened; how that is put into words is the
/// page's matter.
abstract interface class RoomReports {
  /// [error] is what the hub answered, [details] any other technical
  /// reason; both only show to who asked for more error messages.
  void reportFailure(
    RoomFailure failure, {
    HubException? error,
    String? details,
  });

  /// [count] is how many messages a notice that tells so is about.
  void showNotice(RoomNotice notice, {int count});
}

/// What the parts of a chat room ask of the page that shows them: all that
/// takes a place on screen to do, so that the parts hold none themselves and
/// run without widgets.
abstract interface class ChatRoomEffects
    implements
        RoomReports,
        MessageKeysEffects,
        ComposerAttachmentsEffects,
        ChatComposerEffects,
        ChatMessageActionsEffects,
        ChatTimelineEffects {
  /// Shows a thread, beside the room where there is room for it.
  @override
  void openThread(
    String rootEventId, {
    bool focusComposer,
    String? jumpToEventId,
  });
}
