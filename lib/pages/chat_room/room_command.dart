/// Runs commands on a room that the user started, reporting their failure.
library;

import 'package:meteor/pages/chat_room/chat_room_effects.dart';
import 'package:meteor/services/native/hub.dart';

/// Runs a fire-and-forget hub command and reports its [failure] unless
/// whoever ran it [isGone] by then. How much the failure needs telling is
/// the failure's own matter: votes and ended polls visibly stay as they
/// were, while what fails to be queued leaves no local echo.
Future<void> runRoomCommand(
  RoomReports reports,
  Future<void> Function() command,
  RoomFailure failure, {
  required bool Function() isGone,
}) async {
  try {
    await command();
  } on HubException catch (error) {
    if (isGone()) return;
    reports.reportFailure(failure, error: error);
  }
}
