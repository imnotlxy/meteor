/// Runs commands on a room that the user started, reporting their failure.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Runs a fire-and-forget hub command. By default its failure is only
/// reported when the user asked for more error messages, as votes and ended
/// polls visibly stay as they were. What fails to be queued leaves no local
/// echo though, so such a command passes [ErrorVisibility.essential].
Future<void> runRoomCommand(
  BuildContext context,
  Future<void> Function() command,
  String failureMessage, {
  ErrorVisibility kind = ErrorVisibility.visible,
}) async {
  try {
    await command();
  } on HubException catch (error) {
    if (!context.mounted) return;
    showHubErrorSnackBar(context, failureMessage, error, kind: kind);
  }
}
