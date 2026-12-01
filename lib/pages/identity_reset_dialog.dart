import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/verification.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/recovery_key_dialog_content.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/widgets/back_scope.dart';
import 'package:meteor/services/account_scope.dart';

/// Opens [url] outside the app, telling whether a browser took it.
typedef OpenApprovalUrl = Future<bool> Function(Uri url);

Future<bool> _openInBrowser(Uri url) =>
    launchUrl(url, mode: LaunchMode.externalApplication);

/// The approval page the homeserver sent, if it may be handed to a browser:
/// only HTTPS pages on a named host, since any other scheme would let the
/// homeserver launch arbitrary apps or send the user over plain HTTP.
@visibleForTesting
Uri? approvalPage(String url) {
  final page = Uri.tryParse(url);
  if (page == null || page.scheme != 'https' || page.host.isEmpty) {
    return null;
  }
  return page;
}

/// Walks the user through resetting their encryption identity: a confirmation
/// that spells out the consequences, the password or browser approval the
/// homeserver asks for, and setting up a new recovery key afterwards. Every
/// step, failure included, stays inside this one dialog.
class IdentityResetDialog extends StatefulWidget {
  const IdentityResetDialog({super.key, this.openUrl = _openInBrowser});

  final OpenApprovalUrl openUrl;

  static Future<void> show(
    BuildContext context, {
    OpenApprovalUrl openUrl = _openInBrowser,
  }) => showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (_) => IdentityResetDialog(openUrl: openUrl),
  );

  @override
  State<IdentityResetDialog> createState() => _IdentityResetDialogState();
}

enum _Stage {
  confirm,
  resetting,
  password,
  approval,
  done,
  creatingRecoveryKey,
  recoveryKey,
  failed,
}

class _IdentityResetDialogState extends State<IdentityResetDialog>
    with AccountScoped {
  final _passwordController = TextEditingController();

  late final AppLifecycleListener _lifecycleListener;

  _Stage _stage = _Stage.confirm;
  bool _understood = false;
  bool _isSubmittingPassword = false;
  bool _passwordRejected = false;
  Uri? _approvalUrl;
  bool _browserFailed = false;
  String? _recoveryKey;
  bool _recoveryKeyCopied = false;
  String? _error;

  /// What the retry button of [_Stage.failed] runs again.
  VoidCallback? _retry;

  bool get _awaitsAuthentication =>
      _stage == _Stage.password || _stage == _Stage.approval;

  @override
  void initState() {
    super.initState();
    // Coming back from the browser is when the approval has most likely
    // been given, and when a request cut off in the background needs
    // replacing.
    _lifecycleListener = AppLifecycleListener(onResume: _retryApproval);
  }

  @override
  void dispose() {
    if (_awaitsAuthentication) _giveUp();
    _lifecycleListener.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _setStage(_Stage stage) {
    if (!mounted) return;
    setState(() => _stage = stage);
  }

  void _failReset(HubException error) {
    if (!mounted || error.isSessionEnd) return;
    setState(() {
      _stage = _Stage.failed;
      _error = hubErrorMessage(
        context.l10n,
        context.l10n.encryptionResetIdentityFailed,
        error,
      );
      _retry = _startReset;
    });
  }

  void _failRecoveryKey(HubException error) {
    if (!mounted || error.isSessionEnd) return;
    setState(() {
      _stage = _Stage.failed;
      _error = hubErrorMessage(
        context.l10n,
        context.l10n.encryptionEnableBackupFailed,
        error,
      );
      _retry = _createRecoveryKey;
    });
  }

  /// Gives up a reset that waits for the user in Rust, which nobody waits
  /// for the answer of.
  void _giveUp() => hub.windDown((account) => account.cancelIdentityReset());

  /// A step of the reset that a session which ended meanwhile, or a dialog
  /// that went, no longer shows: one that waits for the user would wait in
  /// Rust for good, so it is given up.
  Future<IdentityResetStep> _step(
    Future<IdentityResetStep> Function(AccountHub account) ask,
  ) async {
    void giveUpWaiting(IdentityResetStep step) {
      if (step is IdentityResetPasswordRequired ||
          step is IdentityResetApprovalRequired) {
        _giveUp();
      }
    }

    final step = await hub.acquire(ask, release: giveUpWaiting);
    if (!mounted) {
      giveUpWaiting(step);
    }
    return step;
  }

  Future<void> _startReset() async {
    _setStage(_Stage.resetting);
    try {
      _apply(await _step((account) => account.startIdentityReset()));
    } on HubException catch (error) {
      _failReset(error);
    }
  }

  void _apply(IdentityResetStep step) {
    if (!mounted) return;
    switch (step) {
      case IdentityResetDone():
        _setStage(_Stage.done);
      case IdentityResetPasswordRequired(:final passwordRejected):
        setState(() {
          _stage = _Stage.password;
          _isSubmittingPassword = false;
          _passwordRejected = passwordRejected;
        });
      case IdentityResetApprovalRequired(:final approvalUrl):
        final page = approvalPage(approvalUrl);
        if (page == null) {
          _rejectApprovalPage();
          return;
        }
        // The user opens the page themselves, after seeing which site it
        // is on.
        setState(() {
          _stage = _Stage.approval;
          _approvalUrl = page;
          _browserFailed = false;
        });
        unawaited(_awaitApproval());
      case IdentityResetCancelled():
        Navigator.of(context).pop();
    }
  }

  void _rejectApprovalPage() {
    _giveUp();
    setState(() {
      _stage = _Stage.failed;
      _error = context.l10n.encryptionResetIdentityApprovalLinkInvalid;
      _retry = _startReset;
    });
  }

  Future<void> _submitPassword() async {
    final password = _passwordController.text;
    if (password.isEmpty || _isSubmittingPassword) return;
    setState(() {
      _isSubmittingPassword = true;
      _passwordRejected = false;
    });
    try {
      final step = await _step(
        (account) => account.submitIdentityResetPassword(password),
      );
      if (step is IdentityResetPasswordRequired) _passwordController.clear();
      _apply(step);
    } on HubException catch (error) {
      _failReset(error);
    }
  }

  Future<void> _openApprovalUrl() async {
    final url = _approvalUrl;
    if (url == null) return;
    final opened = await widget.openUrl(url);
    if (!mounted) return;
    setState(() => _browserFailed = !opened);
  }

  Future<void> _awaitApproval() async {
    try {
      _apply(await _step((account) => account.awaitIdentityResetApproval()));
    } on HubException catch (error) {
      if (_stage != _Stage.approval) return;
      _failReset(error);
    }
  }

  void _retryApproval() {
    if (_stage == _Stage.approval) {
      hub.windDown((account) => account.retryIdentityResetApproval());
    }
  }

  /// Leaving the password prompt or the browser approval abandons the reset
  /// on the Rust side too; the dialog closes when the wait reports it.
  Future<void> _cancel() async {
    final waitsForApproval = _stage == _Stage.approval;
    try {
      await hub.cancelIdentityReset();
    } on HubException catch (error) {
      // The reset is given up all the same, and the dialog goes with its
      // session.
      if (error.isSessionEnd) return;
      rethrow;
    }
    if (!waitsForApproval && mounted) Navigator.of(context).pop();
  }

  Future<void> _createRecoveryKey() async {
    _setStage(_Stage.creatingRecoveryKey);
    try {
      final recoveryKey = await hub.enableBackup();
      if (!mounted) return;
      setState(() {
        _stage = _Stage.recoveryKey;
        _recoveryKey = recoveryKey;
      });
    } on HubException catch (error) {
      _failRecoveryKey(error);
    }
  }

  Future<void> _copyRecoveryKey() async {
    final recoveryKey = _recoveryKey;
    if (recoveryKey == null) return;
    await Clipboard.setData(ClipboardData(text: recoveryKey));
    if (!mounted) return;
    setState(() => _recoveryKeyCopied = true);
  }

  void _close() => Navigator.of(context).pop();

  /// Escape and the Android back button close only the stages where nothing
  /// is lost: leaving authentication cancels the reset like its Cancel
  /// button, and a reset or a new recovery key in flight cannot be dropped.
  @override
  Widget build(BuildContext context) {
    return BackScope(
      canPop: switch (_stage) {
        _Stage.confirm || _Stage.done || _Stage.failed => true,
        _ => false,
      },
      onBack: () {
        if (_awaitsAuthentication) unawaited(_cancel());
      },
      child: _buildStage(context),
    );
  }

  Widget _buildStage(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;
    final destructiveStyle = FilledButton.styleFrom(
      backgroundColor: colorScheme.error,
      foregroundColor: colorScheme.onError,
    );

    return switch (_stage) {
      _Stage.confirm => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded, color: colorScheme.error),
        title: Text(l10n.encryptionResetIdentityTitle),
        constraints: const BoxConstraints(maxWidth: 560),
        content: _ConfirmContent(
          understood: _understood,
          onUnderstoodChanged: (value) => setState(() => _understood = value),
        ),
        actions: [
          TextButton(onPressed: _close, child: Text(l10n.cancel)),
          FilledButton(
            key: const ValueKey('identity-reset-confirm'),
            onPressed: _understood ? _startReset : null,
            style: destructiveStyle,
            child: Text(l10n.encryptionResetIdentityConfirm),
          ),
        ],
      ),
      _Stage.resetting => AlertDialog(
        icon: Icon(Icons.warning_amber_rounded, color: colorScheme.error),
        title: Text(l10n.encryptionResetIdentityTitle),
        content: _ProgressContent(l10n.encryptionResettingIdentity),
      ),
      _Stage.password => AlertDialog(
        icon: const Icon(Icons.password),
        title: Text(l10n.encryptionResetIdentityPasswordTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(l10n.encryptionResetIdentityPasswordMessage),
            const SizedBox(height: 16),
            FocusReturn(
              busy: _isSubmittingPassword,
              child: TextField(
                key: const ValueKey('identity-reset-password'),
                controller: _passwordController,
                enabled: !_isSubmittingPassword,
                autofocus: true,
                obscureText: true,
                maxLines: 1,
                decoration: InputDecoration(
                  labelText: l10n.encryptionResetIdentityPasswordLabel,
                  errorText: _passwordRejected
                      ? l10n.encryptionResetIdentityWrongPassword
                      : null,
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _submitPassword(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: _isSubmittingPassword ? null : _cancel,
            child: Text(l10n.cancel),
          ),
          FilledButton(
            onPressed: _isSubmittingPassword || _passwordController.text.isEmpty
                ? null
                : _submitPassword,
            style: destructiveStyle,
            child: _isSubmittingPassword
                ? SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: colorScheme.onSurfaceVariant,
                    ),
                  )
                : Text(l10n.encryptionResetIdentityConfirm),
          ),
        ],
      ),
      _Stage.approval => AlertDialog(
        icon: const Icon(Icons.open_in_browser),
        title: Text(l10n.encryptionResetIdentityApprovalTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ProgressContent(l10n.encryptionResetIdentityApprovalMessage),
            if (_approvalUrl case final page?) ...[
              const SizedBox(height: 16),
              _ApprovalSite(page),
            ],
            MotionReveal(
              pace: RevealPace.strip,
              child: _browserFailed
                  ? Padding(
                      padding: const EdgeInsets.only(top: 16),
                      child: InlineError(
                        l10n.encryptionResetIdentityOpenBrowserFailed,
                      ),
                    )
                  : null,
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: _cancel, child: Text(l10n.cancel)),
          TextButton(
            onPressed: _retryApproval,
            child: Text(l10n.encryptionResetIdentityApproved),
          ),
          FilledButton.icon(
            key: const ValueKey('identity-reset-open-approval'),
            onPressed: _openApprovalUrl,
            icon: const Icon(Icons.open_in_new),
            label: Text(l10n.encryptionResetIdentityOpenBrowser),
          ),
        ],
      ),
      _Stage.done => AlertDialog(
        icon: Icon(Icons.verified_user, color: colorScheme.primary),
        title: Text(l10n.encryptionResetIdentityDoneTitle),
        constraints: const BoxConstraints(maxWidth: 560),
        content: Text(l10n.encryptionResetIdentityDoneMessage),
        actions: [
          TextButton(
            onPressed: _close,
            child: Text(l10n.encryptionResetIdentityLater),
          ),
          FilledButton(
            onPressed: _createRecoveryKey,
            child: Text(l10n.encryptionResetIdentitySetUpRecovery),
          ),
        ],
      ),
      _Stage.creatingRecoveryKey || _Stage.recoveryKey => AlertDialog(
        icon: Icon(Icons.key, color: colorScheme.primary),
        title: Text(l10n.encryptionResetIdentitySetUpRecovery),
        content: RecoveryKeyDialogContent(
          isLoading: _stage == _Stage.creatingRecoveryKey,
          recoveryKey: _recoveryKey,
          error: null,
          idleMessage: l10n.encryptionResetIdentityDoneMessage,
          loadingMessage: l10n.encryptionEnablingBackup,
          successMessage: l10n.encryptionSaveNewRecoveryKey,
        ),
        actions: [
          if (_stage == _Stage.recoveryKey) ...[
            TextButton(
              onPressed: _close,
              child: Text(l10n.encryptionRecoveryKeySaved),
            ),
            FilledButton.tonalIcon(
              onPressed: _copyRecoveryKey,
              icon: Icon(_recoveryKeyCopied ? Icons.check : Icons.copy),
              label: Text(
                _recoveryKeyCopied
                    ? l10n.encryptionRecoveryKeyCopiedLabel
                    : l10n.encryptionCopyKey,
              ),
            ),
          ],
        ],
      ),
      _Stage.failed => AlertDialog(
        icon: Icon(Icons.error_outline, color: colorScheme.error),
        title: Text(l10n.encryptionResetIdentityTitle),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InlineError(_error ?? l10n.encryptionResetIdentityFailed),
            const SizedBox(height: 12),
            Text(l10n.encryptionResetIdentityRetryHint),
          ],
        ),
        actions: [
          TextButton(onPressed: _close, child: Text(l10n.close)),
          FilledButton(onPressed: _retry, child: Text(l10n.retry)),
        ],
      ),
    };
  }
}

/// The consequences of a reset and the checkbox that has to be ticked
/// before it can start, so a stray tap cannot reset the identity.
class _ConfirmContent extends StatelessWidget {
  const _ConfirmContent({
    required this.understood,
    required this.onUnderstoodChanged,
  });

  final bool understood;
  final ValueChanged<bool> onUnderstoodChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final consequences = [
      (Icons.people_outline, l10n.encryptionResetIdentityConsequenceContacts),
      (Icons.devices_outlined, l10n.encryptionResetIdentityConsequenceDevices),
      (Icons.history, l10n.encryptionResetIdentityConsequenceBackup),
      (Icons.key_outlined, l10n.encryptionResetIdentityConsequenceLocalKeys),
    ];

    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l10n.encryptionResetIdentityMessage),
          const SizedBox(height: 8),
          for (final (icon, text) in consequences)
            ListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              leading: Icon(icon),
              title: Text(text),
            ),
          CheckboxListTile(
            key: const ValueKey('identity-reset-understood'),
            contentPadding: EdgeInsets.zero,
            controlAffinity: ListTileControlAffinity.leading,
            value: understood,
            onChanged: (value) => onUnderstoodChanged(value ?? false),
            title: Text(l10n.encryptionResetIdentityUnderstand),
          ),
        ],
      ),
    );
  }
}

/// The site the approval page is on, so the user knows where the browser
/// goes before opening it.
class _ApprovalSite extends StatelessWidget {
  const _ApprovalSite(this.page);

  final Uri page;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(Icons.lock_outline, color: colorScheme.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    context.l10n.encryptionResetIdentityApprovalSite,
                    style: textTheme.labelMedium?.copyWith(
                      color: colorScheme.onSurfaceVariant,
                    ),
                  ),
                  SelectableText(
                    page.origin,
                    key: const ValueKey('identity-reset-approval-site'),
                    style: textTheme.titleSmall,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ProgressContent extends StatelessWidget {
  const _ProgressContent(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(strokeWidth: 3),
        ),
        const SizedBox(width: 16),
        Flexible(child: Text(message)),
      ],
    );
  }
}
