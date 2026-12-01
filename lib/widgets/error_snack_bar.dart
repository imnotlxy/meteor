/// The single entry point for error snackbars. Most failures stay quiet unless
/// the user turned on "Show more error messages" in the general settings.
library;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/services/native/hub.dart';

/// How much a failure needs a snackbar when "Show more error messages" is off.
enum ErrorVisibility {
  /// Not triggered by the user (sync, prefetch, read receipts…). Hidden.
  background,

  /// User-initiated, but the UI already shows the outcome (a reverted switch,
  /// a red local echo, an item that stays). Hidden.
  visible,

  /// The user would otherwise believe the action succeeded or that nothing
  /// happened. Shown, but without the technical details.
  essential,
}

/// Shows [message] as an error snackbar if [kind] warrants it.
///
/// [details] is the raw technical error, appended only when the user opted
/// into more error messages. A message identical to one already shown or
/// queued is dropped, so repeated failures never pile up.
void showErrorSnackBar(
  BuildContext context,
  String message, {
  String? details,
  ErrorVisibility kind = ErrorVisibility.visible,
}) {
  showErrorSnackBarOn(
    ScaffoldMessenger.of(context),
    message,
    details: details,
    kind: kind,
  );
}

/// Like [showErrorSnackBar], for callers that captured the messenger before
/// an `await` or own a dedicated [ScaffoldMessenger].
void showErrorSnackBarOn(
  ScaffoldMessengerState messenger,
  String message, {
  String? details,
  ErrorVisibility kind = ErrorVisibility.visible,
}) {
  final showMore =
      AppSettingsScope.maybeRead(messenger.context)?.showMoreErrorMessages ??
      false;
  if (!showMore && kind != ErrorVisibility.essential) {
    return;
  }

  final trimmedDetails = details?.trim() ?? '';
  final text =
      showMore && trimmedDetails.isNotEmpty && trimmedDetails != message
      ? '$message\n$trimmedDetails'
      : message;

  final pending = _pendingTexts[messenger] ??= <String>{};
  if (!pending.add(text)) {
    return;
  }
  messenger
      .showSnackBar(SnackBar(content: Text(text)))
      .closed
      .whenComplete(() => pending.remove(text));
}

final _pendingTexts = Expando<Set<String>>('pendingErrorSnackBarTexts');

/// Shows a failed hub command as "[action]: [reason]", with the raw Rust
/// error as [showErrorSnackBar] details.
void showHubErrorSnackBar(
  BuildContext context,
  String action,
  HubException error, {
  ErrorVisibility kind = ErrorVisibility.visible,
}) {
  showHubErrorSnackBarOn(
    ScaffoldMessenger.of(context),
    action,
    error,
    kind: kind,
  );
}

/// Like [showHubErrorSnackBar], for a captured [ScaffoldMessengerState].
///
/// Says nothing of a command the end of its session cut short: its answer
/// was dropped, which tells nothing of what the account did, and the user
/// is looking at another account or the sign-in page by then.
void showHubErrorSnackBarOn(
  ScaffoldMessengerState messenger,
  String action,
  HubException error, {
  ErrorVisibility kind = ErrorVisibility.visible,
}) {
  if (error.isSessionEnd) {
    return;
  }
  showErrorSnackBarOn(
    messenger,
    hubErrorMessage(AppLocalizations.of(messenger.context), action, error),
    details: error.details,
    kind: kind,
  );
}
