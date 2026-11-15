/// Localized, non-technical wording for failed hub commands. The raw Rust
/// message ([HubException.details]) is only ever shown as snackbar details.
library;

import 'package:meteor/l10n/app_localizations.dart';
import 'package:meteor/services/native/hub.dart';

/// A short sentence describing why [error] happened, e.g. "No network
/// connection".
String describeHubError(AppLocalizations l10n, HubException error) =>
    describeHubErrorCode(l10n, error.code);

String describeHubErrorCode(AppLocalizations l10n, HubErrorCode code) {
  return switch (code) {
    HubErrorCode.network => l10n.errorNetwork,
    HubErrorCode.timeout => l10n.errorTimeout,
    HubErrorCode.rateLimited => l10n.errorRateLimited,
    HubErrorCode.forbidden => l10n.errorForbidden,
    HubErrorCode.sessionEnded => l10n.errorSessionEnded,
    HubErrorCode.notFound => l10n.errorNotFound,
    HubErrorCode.tooLarge => l10n.errorTooLarge,
    HubErrorCode.storageFull => l10n.transferFailureStorageFull,
    HubErrorCode.unsupported => l10n.errorUnsupported,
    HubErrorCode.server => l10n.errorServer,
    HubErrorCode.invalid => l10n.errorInvalid,
    HubErrorCode.incorrectPassword => l10n.errorIncorrectPassword,
    HubErrorCode.userDeactivated => l10n.errorUserDeactivated,
    HubErrorCode.userLocked => l10n.errorUserLocked,
    HubErrorCode.loginCancelled => l10n.errorLoginCancelled,
    HubErrorCode.accountExists => l10n.errorAccountExists,
    HubErrorCode.accountInUse => l10n.errorAccountInUse,
    HubErrorCode.refreshTokensRequired => l10n.errorRefreshTokensRequired,
    HubErrorCode.needsSignIn => l10n.accountsNeedsSignIn,
    HubErrorCode.wrongAccount => l10n.errorWrongAccount,
    HubErrorCode.folderExists => l10n.roomFolderNameTaken,
    HubErrorCode.metadataNotRemovable => l10n.attachmentMetadataNotRemovable(
      l10n.attachmentSendOriginal,
    ),
    HubErrorCode.addressInUse => l10n.errorAddressInUse,
    HubErrorCode.invalidServerAddress => l10n.errorInvalidServerAddress,
    HubErrorCode.serverNotFound => l10n.errorServerNotFound,
    HubErrorCode.notMatrixServer => l10n.errorNotMatrixServer,
    HubErrorCode.insecureDiscovery => l10n.errorInsecureDiscovery,
    HubErrorCode.syncKeepsFailing => l10n.errorSyncKeepsFailing,
    HubErrorCode.cancelled || HubErrorCode.unknown => l10n.errorUnknown,
  };
}

/// Why sync fails, for the sync details. A homeserver only lacks what sync
/// needs in one way, which the generic wording would not tell.
String describeSyncError(AppLocalizations l10n, HubErrorCode code) =>
    code == HubErrorCode.unsupported
    ? l10n.loginSlidingSyncUnsupported
    : describeHubErrorCode(l10n, code);

/// [action] (e.g. "Could not pin message") followed by the reason when the
/// category adds information; an unknown category adds nothing but noise.
String hubErrorMessage(
  AppLocalizations l10n,
  String action,
  HubException error,
) => hubErrorCodeMessage(l10n, action, error.code);

String hubErrorCodeMessage(
  AppLocalizations l10n,
  String action,
  HubErrorCode? code,
) {
  if (code == null || code == HubErrorCode.unknown) {
    return action;
  }
  return l10n.errorWithReason(action, describeHubErrorCode(l10n, code));
}

/// [error] as a [HubException]; anything else is uncategorized.
HubException asHubException(Object error) =>
    error is HubException ? error : HubException('$error');
