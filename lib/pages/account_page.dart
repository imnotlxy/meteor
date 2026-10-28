import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/account_info_store.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/push/push_manager.dart';

/// Account-level security actions: changing the password and permanently
/// deactivating the account. Both are confirmed with the current password
/// through the homeserver's user-interactive authentication.
class AccountPage extends StatefulWidget {
  const AccountPage({super.key});

  @override
  State<AccountPage> createState() => _AccountPageState();
}

class _AccountPageState extends State<AccountPage> {
  String? _matrixId = AccountInfoStore.instance.profile?.matrixId;

  @override
  void initState() {
    super.initState();
    if (_matrixId == null) {
      unawaited(_loadMatrixId());
    }
  }

  Future<void> _loadMatrixId() async {
    try {
      final profile = await AccountInfoStore.instance.fetch();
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
    final pageWidth = MediaQuery.sizeOf(context).width;
    final horizontalPadding = pageWidth >= 720 ? 32.0 : 20.0;

    return Scaffold(
      appBar: AppBar(title: const Text('Account')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: ListView(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                12,
                horizontalPadding,
                28,
              ),
              children: [
                const _ChangePasswordCard(),
                const SizedBox(height: 24),
                _DeactivateAccountCard(matrixId: _matrixId),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.title, {this.color});

  final String title;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: Theme.of(context).textTheme.titleMedium
          ?.copyWith(fontWeight: FontWeight.w700, color: color),
    );
  }
}

class _ChangePasswordCard extends StatefulWidget {
  const _ChangePasswordCard();

  @override
  State<_ChangePasswordCard> createState() => _ChangePasswordCardState();
}

class _ChangePasswordCardState extends State<_ChangePasswordCard> {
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
      await Hub.changePassword(
        currentPassword: _currentPasswordController.text,
        newPassword: _newPasswordController.text,
      );
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isSaving = false;
        _errorMessage = error.message;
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
      ..showSnackBar(const SnackBar(content: Text('Password changed')));
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final errorMessage = _errorMessage;

    return Card.outlined(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const _SectionTitle('Change password'),
              const SizedBox(height: 4),
              Text(
                'Your homeserver may sign out your other sessions after the '
                'password changes.',
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: colorScheme.onSurfaceVariant),
              ),
              const SizedBox(height: 16),
              _PasswordField(
                controller: _currentPasswordController,
                label: 'Current password',
                enabled: !_isSaving,
                validator: (value) => (value ?? '').isEmpty
                    ? 'Enter your current password'
                    : null,
              ),
              const SizedBox(height: 12),
              _PasswordField(
                controller: _newPasswordController,
                label: 'New password',
                enabled: !_isSaving,
                validator: (value) {
                  if ((value ?? '').isEmpty) {
                    return 'Enter a new password';
                  }
                  if (value == _currentPasswordController.text) {
                    return 'Choose a password different from the current one';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              _PasswordField(
                controller: _confirmPasswordController,
                label: 'Confirm new password',
                enabled: !_isSaving,
                validator: (value) => value != _newPasswordController.text
                    ? 'Passwords do not match'
                    : null,
                onSubmitted: (_) => _changePassword(),
              ),
              if (errorMessage != null) ...[
                const SizedBox(height: 12),
                Text(errorMessage, style: TextStyle(color: colorScheme.error)),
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
                            color: colorScheme.onPrimary,
                          ),
                        )
                      : const Icon(Icons.password_rounded),
                  label: Text(_isSaving ? 'Changing...' : 'Change password'),
                ),
              ),
            ],
          ),
        ),
      ),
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
    return TextFormField(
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
    );
  }
}

class _DeactivateAccountCard extends StatelessWidget {
  const _DeactivateAccountCard({required this.matrixId});

  final String? matrixId;

  Future<void> _openDeactivateDialog(BuildContext context) async {
    final matrixId = this.matrixId;
    if (matrixId == null) {
      return;
    }
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _DeactivateAccountDialog(
        matrixId: matrixId,
        pushManager: PushManagerScope.of(context),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Card.outlined(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colorScheme.error),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _SectionTitle('Deactivate account', color: colorScheme.error),
            const SizedBox(height: 4),
            Text(
              'Permanently disables your account. You will be signed out '
              'everywhere, leave all rooms, and nobody will be able to log in '
              'with this account again. This cannot be undone.',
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
                label: const Text('Deactivate account'),
                style: FilledButton.styleFrom(
                  backgroundColor: colorScheme.error,
                  foregroundColor: colorScheme.onError,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Requires typing the full Matrix ID and the password before deactivating,
/// so the irreversible request can't be sent by an accidental tap.
class _DeactivateAccountDialog extends StatefulWidget {
  const _DeactivateAccountDialog({
    required this.matrixId,
    required this.pushManager,
  });

  final String matrixId;
  final PushManager pushManager;

  @override
  State<_DeactivateAccountDialog> createState() =>
      _DeactivateAccountDialogState();
}

class _DeactivateAccountDialogState extends State<_DeactivateAccountDialog> {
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
    // Navigation to the login screen is handled by main.dart via
    // `HubEvents.loggedOut`, which Rust emits once the account is gone.
    try {
      await Hub.deactivateAccount(password: _passwordController.text);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isDeactivating = false;
        _errorMessage = error.message;
      });
      return;
    }
    AccountInfoStore.instance.clear();
    // The homeserver drops the account's pushers on deactivation; this only
    // forgets the local registration and invalidates the transport token.
    unawaited(widget.pushManager.unregisterForLogout());
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final errorMessage = _errorMessage;

    return AlertDialog(
      icon: Icon(Icons.warning_amber_rounded, color: colorScheme.error),
      title: const Text('Deactivate account?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'This permanently deactivates your account. You cannot '
              'reactivate it, and your user ID cannot be registered again.',
            ),
            const SizedBox(height: 16),
            Text.rich(
              TextSpan(
                children: [
                  const TextSpan(text: 'Type '),
                  TextSpan(
                    text: widget.matrixId,
                    style: const TextStyle(fontWeight: FontWeight.w700),
                  ),
                  const TextSpan(text: ' to confirm.'),
                ],
              ),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _confirmationController,
              enabled: !_isDeactivating,
              autocorrect: false,
              enableSuggestions: false,
              decoration: const InputDecoration(labelText: 'Matrix ID'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _passwordController,
              enabled: !_isDeactivating,
              obscureText: true,
              maxLines: 1,
              decoration: const InputDecoration(labelText: 'Password'),
              onSubmitted: (_) => _deactivate(),
            ),
            if (errorMessage != null) ...[
              const SizedBox(height: 12),
              Text(errorMessage, style: TextStyle(color: colorScheme.error)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _isDeactivating ? null : () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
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
                    color: colorScheme.onError,
                  ),
                )
              : const Text('Deactivate'),
        ),
      ],
    );
  }
}
