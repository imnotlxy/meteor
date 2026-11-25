// The operating system's view of calls: Android's Telecom, its phone call
// foreground service and the call notifications. The call center reports
// what its calls do, and hears what the user did to them outside the app's
// screens. iOS only tells where a call plays (apple_call_system.dart), and
// elsewhere there is no such system and nothing is told.
//
// LiveKit's only way to leave Android's audio mode, focus and routing alone
// is experimental.
// ignore_for_file: experimental_member_use
import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:livekit_client/livekit_client.dart' as livekit;
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/services/app_data_directory.dart';
import 'package:meteor_telecom/meteor_telecom.dart';

import 'apple_call_system.dart';
import 'call_center.dart';
import 'ring_watch.dart';

export 'package:meteor_telecom/meteor_telecom.dart'
    show
        TelecomAction,
        TelecomAnswerPending,
        TelecomCall,
        TelecomDecline,
        TelecomEnd,
        TelecomHangUp,
        TelecomMute,
        TelecomRing,
        TelecomRoute,
        TelecomRouteKind,
        TelecomRoutes;

abstract interface class CallSystem {
  /// Whether the system took the call, and with it its audio and where that
  /// plays.
  Future<bool> dial(TelecomCall call);

  /// As [dial], for a call the user answered here.
  Future<bool> answer(TelecomCall call);

  /// Rings [call] until the ring this returns is stopped or let go of;
  /// `null` where nothing rings.
  Future<TelecomRing?> ring(TelecomCall call);

  Future<void> activate(String? accountId, String roomId);

  Future<void> setVideo(String? accountId, String roomId, bool video);

  /// The user may have let the app use the microphone or the camera since
  /// the system last looked, which it needs to capture in the background.
  Future<void> permissionsChanged();

  /// Throws [CallRouteGone] or [CallRouteRefused] when the call does not
  /// come to play there.
  Future<void> route(String? accountId, String roomId, String routeId);

  Future<void> end(String? accountId, String roomId, TelecomEnd end);

  /// The call of [ring] stopped ringing, for the reason [end].
  Future<void> ringStopped(TelecomRing ring, TelecomEnd end);

  /// Whoever rang [ring] no longer follows it, nor knows why it stopped.
  Future<void> release(TelecomRing ring);

  /// The ringing call the user answered from its notification, until an
  /// app of its account answers it.
  Future<TelecomCall?> pendingAnswer();

  /// The app gave up on answering the call [pendingAnswer] told of in
  /// [roomId], which no longer shows over the lock screen then.
  Future<void> abandonAnswer(String? accountId, String roomId);

  Stream<TelecomAction> get actions;
}

/// The route asked for is no longer one the system lists. The system tells
/// its routes anew when one goes.
class CallRouteGone implements Exception {
  const CallRouteGone();
}

/// The system could not play where it was asked to.
class CallRouteRefused implements Exception {
  const CallRouteRefused();
}

/// Platforms where the app alone has its calls.
class NoCallSystem implements CallSystem {
  const NoCallSystem();

  @override
  Future<bool> dial(TelecomCall call) async => false;

  @override
  Future<bool> answer(TelecomCall call) async => false;

  @override
  Future<TelecomRing?> ring(TelecomCall call) async => null;

  @override
  Future<void> activate(String? accountId, String roomId) async {}

  @override
  Future<void> setVideo(String? accountId, String roomId, bool video) async {}

  @override
  Future<void> permissionsChanged() async {}

  @override
  Future<void> route(String? accountId, String roomId, String routeId) async {}

  @override
  Future<void> end(String? accountId, String roomId, TelecomEnd end) async {}

  @override
  Future<void> ringStopped(TelecomRing ring, TelecomEnd end) async {}

  @override
  Future<void> release(TelecomRing ring) async {}

  @override
  Future<TelecomCall?> pendingAnswer() async => null;

  @override
  Future<void> abandonAnswer(String? accountId, String roomId) async {}

  @override
  Stream<TelecomAction> get actions => const Stream.empty();
}

/// Android's Telecom. While it has a call it sets the audio mode and routes
/// the audio, which LiveKit otherwise does, so LiveKit stands back then.
class TelecomCallSystem implements CallSystem {
  TelecomCallSystem(this._l10n);

  /// The system of this platform.
  static CallSystem platform(AppLocalizations Function() l10n) {
    if (Platform.isIOS) return AppleCallSystem();
    if (!Platform.isAndroid) return const NoCallSystem();
    unawaited(
      MeteorTelecom.instance.setDeclineHandler(declineFromNotificationMain),
    );
    return TelecomCallSystem(l10n);
  }

  final AppLocalizations Function() _l10n;
  final _telecom = MeteorTelecom.instance;

  @override
  Future<bool> dial(TelecomCall call) async =>
      _audioTaken(await _telecom.dial(call, telecomLabelsOf(_l10n(), call)));

  @override
  Future<bool> answer(TelecomCall call) async =>
      _audioTaken(await _telecom.answer(call, telecomLabelsOf(_l10n(), call)));

  Future<bool> _audioTaken(bool taken) async {
    await livekit.AudioManager.instance.setAudioSessionManagementMode(
      taken
          ? livekit.AudioSessionManagementMode.manual
          : livekit.AudioSessionManagementMode.automatic,
    );
    return taken;
  }

  @override
  Future<TelecomRing?> ring(TelecomCall call) =>
      _telecom.ring(call, telecomLabelsOf(_l10n(), call));

  @override
  Future<void> activate(String? accountId, String roomId) =>
      _telecom.activate(accountId, roomId);

  @override
  Future<void> setVideo(String? accountId, String roomId, bool video) =>
      _telecom.setVideo(accountId, roomId, video);

  @override
  Future<void> permissionsChanged() => _telecom.permissionsChanged();

  @override
  Future<void> route(String? accountId, String roomId, String routeId) =>
      _telecom.route(accountId, roomId, routeId);

  @override
  Future<void> end(String? accountId, String roomId, TelecomEnd end) =>
      _telecom.end(accountId, roomId, end);

  @override
  Future<void> ringStopped(TelecomRing ring, TelecomEnd end) =>
      _telecom.ringStopped(ring, end);

  @override
  Future<void> release(TelecomRing ring) => _telecom.release(ring);

  @override
  Future<TelecomCall?> pendingAnswer() => _telecom.pendingAnswer();

  @override
  Future<void> abandonAnswer(String? accountId, String roomId) =>
      _telecom.abandonAnswer(accountId, roomId);

  @override
  Stream<TelecomAction> get actions => _telecom.actions;
}

// Meteor answers every call with the microphone only, so a call the caller
// started with video still rings as a voice call. Once in the call, the
// notification follows the camera of this device.
TelecomLabels telecomLabelsOf(AppLocalizations l10n, TelecomCall call) =>
    TelecomLabels(
      ringingChannel: l10n.callChannelRinging,
      ongoingChannel: l10n.callChannelOngoing,
      incoming: l10n.callIncomingVoice,
      ongoing: l10n.callTileOngoing('voice'),
      ongoingVideo: l10n.callTileOngoing('video'),
      dialing: l10n.callCalling,
      answer: l10n.callAnswer,
      decline: l10n.callDecline,
      hangUp: l10n.callHangUp,
      sharing: l10n.callSharingScreen,
      stopSharing: l10n.callStopScreenShare,
    );

/// How Telecom tells of the end of a call this device was in.
TelecomEnd telecomEndOf(CallEnd end) => switch (end) {
  CallEnd.othersLeft ||
  CallEnd.declined ||
  CallEnd.slotClosed => TelecomEnd.remote,
  CallEnd.unanswered => TelecomEnd.canceled,
  CallEnd.removedElsewhere => TelecomEnd.other,
};

/// The account an answer from a call's notification brings in front, for
/// its call center to answer: none while calls are off, as no call center
/// answers then, nor for the account already in front.
String? accountToAnswerIn(
  TelecomAction action, {
  required bool callsEnabled,
  required String? inFront,
}) {
  if (!callsEnabled || action is! TelecomAnswerPending) return null;
  final accountId = action.call.accountId;
  return accountId == inFront ? null : accountId;
}

/// How Telecom tells of a ring that stopped before the user answered it
/// here.
TelecomEnd telecomEndOfRing(RingEnd end) => switch (end) {
  RingEnd.declined => TelecomEnd.rejected,
  RingEnd.answered => TelecomEnd.answeredElsewhere,
  RingEnd.callerLeft || RingEnd.rangOut || RingEnd.untold => TelecomEnd.missed,
};

/// Takes the declines of calls whose notification outlived the process that
/// rang them to the server, in the engine the plugin starts for that.
@pragma('vm:entry-point')
Future<void> declineFromNotificationMain() async {
  WidgetsFlutterBinding.ensureInitialized();
  final telecom = MeteorTelecom.instance;
  final dataDir = await AppDataDirectory.resolve();
  for (
    var declines = await telecom.takeDeclines();
    declines.isNotEmpty;
    declines = await telecom.takeDeclines()
  ) {
    for (final call in declines) {
      final eventId = call.eventId;
      if (eventId == null) continue;
      await declineRingingCall(
        dataDir: dataDir,
        accountId: call.accountId,
        roomId: call.roomId,
        eventId: eventId,
      );
    }
  }
}
