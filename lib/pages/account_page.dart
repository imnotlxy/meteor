import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/settings_group.dart';
import 'package:meteor/widgets/motion_reveal.dart';
import 'package:meteor/widgets/focus_return.dart';
import 'package:meteor/services/account_scope.dart';

/// Account-level security actions: changing the password and permanently
/// deactivating the account. Both are confirmed with the current password
/// through the homeserver's user-interactive authentication.
class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> with AccountScoped {
  late String? _matrixId = account.accountInfo.profile?.matrixId;

  @override
  void initState() {
    super.initState();
    if (_matrixId == null) {
      unawaited(_loadMatrixId());
    }
  }

  Future<void> _loadMatrixId() async {
    try {
      final profile = await account.accountInfo.fetch();
      if (!mounted || profile == null) return;
      setState(() {
        _matrixId = profile.matrixId;
      });
    } on HubException {
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.accountTitle)),
      body: SafeArea(
        child: SettingsListView(
          children: [
            const _ChangePasswordGroup(),
            _DeactivateAccountGroup(matrixId: _matrixId),
          ],
        ),
      ),
    );
  }
}

class _ChangePasswordGroup extends StatefulWidget {
  const _ChangePasswordGroup();

  @override
  State<_ChangePasswordGroup> createState() => _ChangePasswordGroupState();
}

class _ChangePasswordGroupState extends State<_ChangePasswordGroup>
    with AccountScoped {
  final _formKey = GlobalKey<FormState>();
  final _currentPasswordController = TextEditingController();
  final _newPasswordController = TextEditingController();
  final _confirmPasswordController = TextEditingController();
  bool _isSaving = false;
  String? _errorMessage;

  @override
  void dispose() {
    _currentPasswordController.dispose();
    _newPasswordController.dispose();
    _confirmPasswordController.dispose();
    super.dispose();
  }

  Future<void> _changePassword() async {
    if (_isSaving || !_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isSaving = true;
      _errorMessage = null;
    });
    try {
      await hub.changePassword(
        currentPassword: _currentPasswordController.text,
        newPassword: _newPasswordController.text,
      );
    } on HubException catch (error) {
      if (!mounted || error.isSessionEnd) return;
      setState(() {
        _isSaving = false;
        _errorMessage = switch (error.code) {
          HubErrorCode.invalid => context.l10n.accountPasswordTooWeak,
          _ => _describePasswordAuthError(
            context.l10n,
            context.l10n.accountChangePasswordFailed,
            error,
          ),
        };
      });
      return;
    }
    if (!mounted) return;

    _formKey.currentState!.reset();
    _currentPasswordController.clear();
    _newPasswordController.clear();
    _confirmPasswordController.clear();
    setState(() {
      _isSaving = false;
    });
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(content: Text(context.l10n.accountPasswordChanged)),
      );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final errorMessage = _errorMessage;
    final l10n = context.l10n;

    return SettingsGroup(
      title: l10n.accountChangePassword,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Form(
            key: _formKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.accountChangePasswordDescription,
                  style: Theme.of(context).textTheme.bodyMedium
                      ?.copyWith(color: colorScheme.onSurfaceVariant),
                ),
                const SizedBox(height: 16),
                _PasswordField(
                  controller: _currentPasswordController,
                  label: l10n.accountCurrentPassword,
                  enabled: !_isSaving,
                  validator: (value) => (value ?? '').isEmpty
                      ? l10n.accountEnterCurrentPassword
                      : null,
                ),
                const SizedBox(height: 12),
                _PasswordField(
                  controller: _newPasswordController,
                  label: l10n.accountNewPassword,
                  enabled: !_isSaving,
                  validator: (value) {
                    if ((value ?? '').isEmpty) {
                      return l10n.accountEnterNewPassword;
                    }
                    if (value == _currentPasswordController.text) {
                      return l10n.accountPasswordMustDiffer;
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                _PasswordField(
                  controller: _confirmPasswordController,
                  label: l10n.accountConfirmNewPassword,
                  enabled: !_isSaving,
                  validator: (value) => value != _newPasswordController.text
                      ? l10n.accountPasswordsDoNotMatch
                      : null,
                  onSubmitted: (_) => _changePassword(),
                ),
                if (errorMessage != null) ...[
                  const SizedBox(height: 12),
                  Text(
                    errorMessage,
                    style: TextStyle(color: colorScheme.error),
                  ),
                ],
                const SizedBox(height: 16),
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: FilledButton.icon(
                    onPressed: _isSaving ? null : _changePassword,
                    icon: _isSaving
                        ? SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: colorScheme.onSurfaceVariant,
                            ),
                          )
                        : const Icon(Icons.password_rounded),
                    label: Text(
                      _isSaving
                          ? l10n.accountChangingPassword
                          : l10n.accountChangePassword,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _PasswordField extends StatelessWidget {
  const _PasswordField({
    required this.controller,
    required this.label,
    required this.enabled,
    required this.validator,
    this.onSubmitted,
  });

  final TextEditingController controller;
  final String label;
  final bool enabled;
  final FormFieldValidator<String> validator;
  final ValueChanged<String>? onSubmitted;

  @override
  Widget build(BuildContext context) {
    return FocusReturn(
      busy: !enabled,
      child: TextFormField(
        controller: controller,
        enabled: enabled,
        obscureText: true,
        maxLines: 1,
        autocorrect: false,
        enableSuggestions: false,
        textInputAction: onSubmitted == null
            ? TextInputAction.next
            : TextInputAction.done,
        decoration: InputDecoration(labelText: label),
        validator: validator,
        onFieldSubmitted: onSubmitted,
      ),
    );
  }
}

class _DeactivateAccountGroup extends StatelessWidget {
  const _DeactivateAccountGroup({required this.matrixId});

  final String? matrixId;

  Future<void> _openDeactivateDialog(BuildContext context) async {
    final matrixId = this.matrixId;
    if (matrixId == null) {
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _DeactivateAccountDialog(matrixId: matrixId),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return SettingsGroup(
      title: context.l10n.accountDeactivate,
      titleColor: colorScheme.error,
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                context.l10n.accountDeactivateDescription,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: FilledButton.icon(
                  onPressed: matrixId == null
                      ? null
                      : () => _openDeactivateDialog(context),
                  icon: const Icon(Icons.no_accounts_outlined),
                  label: Text(context.l10n.accountDeactivate),
                  style: FilledButton.styleFrom(
                    backgroundColor: colorScheme.error,
                    foregroundColor: colorScheme.onError,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Requires typing the full Matrix ID and the password before deactivating,
/// so the irreversible request can't be sent by an accidental tap.
class _DeactivateAccountDialog extends StatefulWidget {
  const _DeactivateAccountDialog({required this.matrixId});

  final String matrixId;

  @override
  State<_DeactivateAccountDialog> createState() =>
      _DeactivateAccountDialogState();
}

class _DeactivateAccountDialogState extends State<_DeactivateAccountDialog>
    with AccountScoped {
  final _confirmationController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _isDeactivating = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _confirmationController.addListener(_handleInputChanged);
    _passwordController.addListener(_handleInputChanged);
  }

  @override
  void dispose() {
    _confirmationController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  bool get _canDeactivate =>
      !_isDeactivating &&
      _confirmationController.text.trim() == widget.matrixId &&
      _passwordController.text.isNotEmpty;

  void _handleInputChanged() {
    setState(() {});
  }

  Future<void> _deactivate() async {
    if (!_canDeactivate) {
      return;
    }

    setState(() {
      _isDeactivating = true;
      _errorMessage = null;
    });
    // Rust emits `HubEvents.loggedOut` once the account is gone, which sends
    // the app back to the login screen and clears the account's caches and
    // push registration like any other logout.
    try {
      await hub.deactivateAccount(password: _passwordController.text);
    } on HubException catch (error) {
      if (!mounted || error.isSessionEnd) return;
      setState(() {
        _isDeactivating = false;
        _errorMessage = _describePasswordAuthError(
          context.l10n,
          context.l10n.accountDeactivateFailed,
          error,
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final errorMessage = _errorMessage;
    final l10n = context.l10n;
    final confirmPrompt = l10n.accountDeactivateTypeToConfirm(widget.matrixId);
    final matrixIdStart = confirmPrompt.indexOf(widget.matrixId);
    final matrixIdEnd = matrixIdStart + widget.matrixId.length;

    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: colorScheme.error),
      title: Text(l10n.accountDeactivateDialogTitle),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(l10n.accountDeactivateDialogMessage),
            const SizedBox(height: 16),
            Text.rich(
              TextSpan(
                children: [
                  TextSpan(text: confirmPrompt.substring(0, matrixIdStart)),
                  TextSpan(
                    text: widget.matrixId,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  TextSpan(text: confirmPrompt.substring(matrixIdEnd)),
                ],
              ),
            ),
            const SizedBox(height: 8),
            FocusReturn(
              busy: _isDeactivating,
              child: TextField(
                controller: _confirmationController,
                enabled: !_isDeactivating,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: l10n.accountMatrixIdLabel,
                ),
              ),
            ),
            const SizedBox(height: 12),
            FocusReturn(
              busy: _isDeactivating,
              child: TextField(
                controller: _passwordController,
                enabled: !_isDeactivating,
                obscureText: true,
                maxLines: 1,
                decoration: InputDecoration(
                  labelText: l10n.accountPasswordLabel,
                ),
                onSubmitted: (_) => _deactivate(),
              ),
            ),
            MotionReveal(
              pace: RevealPace.strip,
              child: errorMessage == null
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        errorMessage,
                        style: TextStyle(color: colorScheme.error),
                      ),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isDeactivating ? null : () => Navigator.of(context).pop(),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: _canDeactivate ? _deactivate : null,
          style: FilledButton.styleFrom(
            backgroundColor: colorScheme.error,
            foregroundColor: colorScheme.onError,
          ),
          child: _isDeactivating
              ? SizedBox.square(
                  dimension: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: colorScheme.onSurfaceVariant,
                  ),
                )
              : Text(l10n.accountDeactivateConfirm),
        ),
      ],
    );
  }
}

String _describePasswordAuthError(
  AppLocalizations l10n,
  String action,
  HubException error,
) {
  return error.code == HubErrorCode.incorrectPassword
      ? l10n.errorIncorrectPassword
      : hubErrorMessage(l10n, action, error);
}
