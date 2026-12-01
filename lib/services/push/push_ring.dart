// A call that a push rang the account into, in a process that may have
// started just for the push: it rings in the system until Rust tells the
// ring is over, and the user's decline from the notification reaches Rust
// from here.
import 'dart:async';
import 'dart:io';

import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/services/call/call_system.dart';
import 'package:meteor/services/call/ring_watch.dart';
import 'package:meteor/services/push/push_notification_content.dart';
import 'package:meteor_telecom/meteor_telecom.dart';

/// Whether the system rings for the call of [content], in place of a
/// message notification.
bool ringsInSystem(PushNotificationContent content) =>
    Platform.isAndroid && content.ringing?.kind == IncomingCallKind.ring;

/// Rings for the call of [content] until it stops ringing. Returns once the
/// system rings; the ring ends by itself later.
Future<void> ringFromPush({
  required PushNotificationContent content,
  required String dataDir,
  required String? accountId,
  required AppLocalizations l10n,
}) async {
  final call = content.ringing;
  if (call == null) return;
  final telecom = MeteorTelecom.instance;
  final reported = TelecomCall(
    roomId: call.roomId,
    accountId: accountId,
    name: content.isDirect
        ? content.title ?? content.roomName ?? call.caller
        : content.senderName ?? call.caller,
    eventId: call.eventId,
    callerId: call.caller,
    video: call.intent == CallIntent.video,
    expiresAt: call.expiresAt,
    avatarPath: content.roomAvatarPath,
  );
  final declines = telecom.actions
      .where(
        (action) =>
            action is TelecomDecline &&
            action.call.accountId == accountId &&
            action.call.eventId == call.eventId,
      )
      .listen(
        (_) => unawaited(
          declineRingingCall(
            dataDir: dataDir,
            accountId: accountId,
            roomId: call.roomId,
            eventId: call.eventId,
          ),
        ),
      );
  await telecom.setDeclineHandler(declineFromNotificationMain);
  final ring = await telecom.ring(reported, telecomLabelsOf(l10n, reported));
  if (!ring.isNew) {
    // The app, or an earlier push, rings for it already, and watches it.
    // Letting go before no longer listening leaves no decline unheard.
    await telecom.release(ring);
    await declines.cancel();
    return;
  }
  unawaited(() async {
    final end = await RingWatch(
      dataDir: dataDir,
      accountId: accountId,
      roomId: call.roomId,
      eventId: call.eventId,
    ).end;
    await (end == RingEnd.untold
        ? telecom.release(ring)
        : telecom.ringStopped(ring, telecomEndOfRing(end)));
    await declines.cancel();
  }());
}
