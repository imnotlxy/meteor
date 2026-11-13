import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:meteor/app_settings.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/account_summary.dart';
import 'package:meteor/models/login_types.dart';
import 'package:meteor/pages/qr_login_page.dart';
import 'package:meteor/pages/share_target_page.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/account_switcher.dart';
import 'package:meteor/widgets/qr_scanner/qr_camera_backend.dart';
import 'package:meteor_files/meteor_files.dart';
import 'package:url_launcher/url_launcher.dart';

/// The entry point for users to sign in to their Matrix account.
///
/// Implements a two-step flow: the user first enters a server name, then the
/// app probes the server for supported login methods and presents the
/// appropriate login UI on a separate page.
///
/// With [isAddingAccount] it signs in to another account next to the ones
/// signed in, which keep running until the new one has signed in.
/// [signInAgainTo] does the same for an account that lost its session, with
/// its server and user filled in; the login then takes that account's place.
class LoginPage extends StatelessWidget {
  const LoginPage({
    this.isAddingAccount = false,
    this.signInAgainTo,
    super.key,
  });

  final bool isAddingAccount;
  final AccountSummary? signInAgainTo;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return Scaffold(
      appBar: isAddingAccount || signInAgainTo != null
          ? AppBar(
              title: Text(
                signInAgainTo == null
                    ? l10n.accountsAddAccount
                    : l10n.accountsSignInAgain,
              ),
            )
          : null,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!isAddingAccount && signInAgainTo == null)
                    const PendingShareNotice(),
                  _ServerInputStep(
                    isAddingAccount: isAddingAccount,
                    signInAgainTo: signInAgainTo,
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header({required this.subtitle});

  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Column(
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colorScheme.primaryContainer,
            borderRadius: const BorderRadius.all(Radius.circular(28)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Icon(
              Icons.chat_bubble_outline,
              size: 48,
              color: colorScheme.onPrimaryContainer,
            ),
          ),
        ),
        const SizedBox(height: 24),
        Text(
          'Meteor',
          style: Theme.of(context).textTheme.headlineLarge
              ?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Text(
          subtitle,
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyLarge
              ?.copyWith(color: colorScheme.onSurfaceVariant),
        ),
      ],
    );
  }
}

class _Divider extends StatelessWidget {
  const _Divider();

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const Expanded(child: Divider()),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            context.l10n.loginOr,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const Expanded(child: Divider()),
      ],
    );
  }
}

/// Step 1: the user enters a server name or URL. The app probes the server
/// for supported login types and navigates to the login methods page on
/// success. The probe runs asynchronously so the UI remains responsive.
class _ServerInputStep extends StatefulWidget {
  const _ServerInputStep({required this.isAddingAccount, this.signInAgainTo});

  final bool isAddingAccount;
  final AccountSummary? signInAgainTo;

  @override
  State<_ServerInputStep> createState() => _ServerInputStepState();
}

class _ServerInputStepState extends State<_ServerInputStep> {
  final _formKey = GlobalKey<FormState>();
  final _serverController = TextEditingController();

  bool _isProbing = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _serverController.text =
        widget.signInAgainTo?.homeserverUrl ??
        AppSettingsScope.maybeRead(context)?.lastLoginServer ??
        '';
  }

  @override
  void dispose() {
    _serverController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final signInAgainTo = widget.signInAgainTo;

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Header(
          subtitle: signInAgainTo != null
              ? l10n.accountsSignInAgainSubtitle(signInAgainTo.userId)
              : widget.isAddingAccount
              ? l10n.accountsAddAccountSubtitle
              : l10n.loginSubtitle,
        ),
        const SizedBox(height: 48),
        Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _serverController,
                decoration: InputDecoration(
                  labelText: l10n.loginServerLabel,
                  hintText: 'matrix.org',
                  prefixIcon: const Icon(Icons.dns),
                  suffixIcon: signInAgainTo != null
                      ? const Icon(Icons.lock_outline)
                      : null,
                ),
                keyboardType: TextInputType.url,
                textInputAction: TextInputAction.go,
                // Replaces the default unfocus, so a rejected value can be
                // corrected right away.
                onEditingComplete: _handleProbe,
                autofillHints: const [AutofillHints.url],
                // An account lives on its server, so another one could never
                // bring it back.
                enabled: signInAgainTo == null,
                // Not disabled while probing: that takes the focus away, and a
                // rejected server is corrected right where it was typed.
                readOnly: _isProbing,
                autovalidateMode: AutovalidateMode.onUserInteraction,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return l10n.loginServerRequired;
                  }
                  return null;
                },
              ),
              const SizedBox(height: 24),
              if (_errorMessage != null) ...[
                Text(
                  _errorMessage!,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.error,
                    fontSize: 14,
                  ),
                  textAlign: TextAlign.center,
                ),
                const SizedBox(height: 16),
              ],
              FilledButton(
                onPressed: _isProbing ? null : _handleProbe,
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: _isProbing
                      ? SizedBox(
                          height: 20,
                          width: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        )
                      : Text(l10n.loginContinue),
                ),
              ),
            ],
          ),
        ),
        if (!widget.isAddingAccount && signInAgainTo == null)
          const SignedInAccountsList(),
      ],
    );
  }

  Future<void> _handleProbe() async {
    if (_isProbing || !_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isProbing = true;
      _errorMessage = null;
    });

    final server = _serverController.text.trim();
    final LoginTypes loginTypes;
    try {
      loginTypes = await Hub.probeLoginTypes(server);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isProbing = false;
        _errorMessage = describeLoginError(
          context.l10n,
          context.l10n.loginServerUnreachable,
          error.code,
        );
      });
      return;
    }
    if (!mounted) return;
    setState(() {
      _isProbing = false;
      _errorMessage = null;
    });
    if (loginTypes.insecure case final insecure?) {
      final goesOn = await showDialog<bool>(
        context: context,
        builder: (_) => _InsecureHomeserverDialog(
          server: server,
          homeserverUrl: loginTypes.homeserverUrl,
          insecure: insecure,
        ),
      );
      if (goesOn != true || !mounted) return;
    }
    unawaited(AppSettingsScope.maybeRead(context)?.setLastLoginServer(server));
    Navigator.of(context).push(
      MaterialPageRoute(
        builder: (_) => _LoginMethodsPage(
          probeResult: loginTypes,
          signInAgainAs: widget.signInAgainTo?.userId,
        ),
      ),
    );
  }
}

/// Asks before signing in to a homeserver without HTTPS: fine on a network
/// the user trusts, as with a server at home, but nowhere else.
class _InsecureHomeserverDialog extends StatelessWidget {
  const _InsecureHomeserverDialog({
    required this.server,
    required this.homeserverUrl,
    required this.insecure,
  });

  final String server;
  final String homeserverUrl;
  final InsecureHomeserver insecure;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    return AlertDialog(
      icon: Icon(Icons.no_encryption_outlined, color: colorScheme.error),
      title: Text(l10n.loginInsecureTitle),
      constraints: const BoxConstraints(maxWidth: 480),
      content: Text(switch (insecure) {
        InsecureHomeserver.plaintext => l10n.loginInsecurePlaintext(
          homeserverUrl,
        ),
        InsecureHomeserver.downgraded => l10n.loginInsecureDowngraded(
          server,
          homeserverUrl,
        ),
      }),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(l10n.cancel),
        ),
        TextButton(
          style: TextButton.styleFrom(foregroundColor: colorScheme.error),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(l10n.loginInsecureContinue),
        ),
      ],
    );
  }
}

/// Step 2: displays the login methods supported by the probed server.
/// The content is organized based on the server's supported login types,
/// showing a password form, a single sign-on section, or both.
class _LoginMethodsPage extends StatelessWidget {
  const _LoginMethodsPage({required this.probeResult, this.signInAgainAs});

  final LoginTypes probeResult;

  /// The user the login has to end up as.
  final String? signInAgainAs;

  @override
  Widget build(BuildContext context) {
    // When the server marks SSO as oauth_aware_preferred, OAuth 2.0 aware
    // clients (like Meteor, which uses client.oauth()) must only offer SSO
    // and suppress the password form even if the server also supports it.
    final showPassword =
        probeResult.supportsPassword && !probeResult.ssoOauthAwarePreferred;
    final showSso = probeResult.supportsSso;
    final hasAnyMethod = showPassword || showSso;

    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.loginSignIn)),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _ServerInfoCard(homeserverUrl: probeResult.homeserverUrl),
                  const SizedBox(height: 32),
                  if (!hasAnyMethod)
                    const _NoMethodsMessage()
                  else ...[
                    if (showPassword) ...[
                      _PasswordLoginForm(
                        homeserverUrl: probeResult.homeserverUrl,
                        signInAgainAs: signInAgainAs,
                      ),
                    ],
                    if (showPassword && showSso) ...[
                      const SizedBox(height: 24),
                      const _Divider(),
                      const SizedBox(height: 24),
                    ],
                    if (showSso)
                      _SsoLoginSection(
                        serverNameOrUrl: probeResult.homeserverUrl,
                        usesOAuth: probeResult.supportsOauth,
                        identityProviders: probeResult.ssoIdentityProviders,
                        // An account that is signed in to again exists.
                        offersRegistration:
                            probeResult.supportsOauth &&
                            probeResult.supportsRegistration &&
                            signInAgainAs == null,
                        signInAgainAs: signInAgainAs,
                      ),
                  ],
                  // Which account the other device lets this one into can't
                  // be asked for, so signing in again goes without.
                  if (signInAgainAs == null)
                    _QrLoginEntry(
                      serverNameOrUrl: probeResult.homeserverUrl,
                      serverLetsScan: probeResult.supportsQrLogin,
                      canShow: probeResult.qrLoginCanShow,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Offers to sign in with the help of a signed-in device, where the server
/// has what that takes and this device can do its part: scan with a camera,
/// or show a code.
class _QrLoginEntry extends StatefulWidget {
  const _QrLoginEntry({
    required this.serverNameOrUrl,
    required this.serverLetsScan,
    required this.canShow,
  });

  final String serverNameOrUrl;
  final bool serverLetsScan;
  final bool canShow;

  @override
  State<_QrLoginEntry> createState() => _QrLoginEntryState();
}

class _QrLoginEntryState extends State<_QrLoginEntry> {
  late final Future<bool> _hasCamera = widget.serverLetsScan
      ? canScanQrCodes()
      : Future.value(false);

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _hasCamera,
      builder: (context, hasCamera) {
        final canScan = hasCamera.data ?? false;
        if (!hasCamera.hasData || !(canScan || widget.canShow)) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: const EdgeInsets.only(top: 16),
          child: OutlinedButton.icon(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => QrLoginPage.signIn(
                  serverNameOrUrl: widget.serverNameOrUrl,
                  canScan: canScan,
                  canShow: widget.canShow,
                ),
              ),
            ),
            icon: const Icon(Icons.qr_code_2_rounded),
            label: Text(context.l10n.qrLoginSignInEntry),
          ),
        );
      },
    );
  }
}

/// Displays the resolved homeserver URL so the user knows which server they
/// are about to log in to.
class _ServerInfoCard extends StatelessWidget {
  const _ServerInfoCard({required this.homeserverUrl});

  final String homeserverUrl;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        children: [
          Icon(Icons.dns, color: Theme.of(context).colorScheme.primary),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  context.l10n.loginServer,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                Text(
                  homeserverUrl,
                  style: Theme.of(context).textTheme.bodyLarge,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _NoMethodsMessage extends StatelessWidget {
  const _NoMethodsMessage();

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 32),
      child: Column(
        children: [
          Icon(
            Icons.search_off,
            size: 48,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 16),
          Text(
            context.l10n.loginNoMethodsTitle,
            style: Theme.of(context).textTheme.titleMedium,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            context.l10n.loginNoMethodsMessage,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
            textAlign: TextAlign.center,
          ),
        ],
      ),
    );
  }
}

/// Password login form. Uses the homeserver URL resolved during probing so
/// the user only needs to enter their credentials.
class _PasswordLoginForm extends StatefulWidget {
  const _PasswordLoginForm({required this.homeserverUrl, this.signInAgainAs});

  final String homeserverUrl;
  final String? signInAgainAs;

  @override
  State<_PasswordLoginForm> createState() => _PasswordLoginFormState();
}

class _PasswordLoginFormState extends State<_PasswordLoginForm> {
  final _formKey = GlobalKey<FormState>();
  late final _usernameController = TextEditingController(
    text: switch (widget.signInAgainAs) {
      final userId? => _localpartOf(userId),
      null => null,
    },
  );
  final _passwordController = TextEditingController();

  bool _isLoading = false;
  bool _isPasswordVisible = false;
  String? _errorMessage;

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.loginPasswordSection,
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.bold),
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _usernameController,
            decoration: InputDecoration(
              labelText: l10n.loginUsername,
              hintText: 'alice',
              prefixIcon: const Icon(Icons.person),
            ),
            textInputAction: TextInputAction.next,
            autofillHints: const [AutofillHints.username],
            // Not disabled while signing in, which would take the focus away
            // from what a failed login has the user correct.
            readOnly: _isLoading,
            // Per field: on the form it would flag the fields not yet reached.
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) {
              if (value == null || value.trim().isEmpty) {
                return l10n.loginUsernameRequired;
              }
              return null;
            },
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _passwordController,
            decoration: InputDecoration(
              labelText: l10n.loginPassword,
              prefixIcon: const Icon(Icons.lock),
              suffixIcon: IconButton(
                onPressed: () =>
                    setState(() => _isPasswordVisible = !_isPasswordVisible),
                tooltip: _isPasswordVisible
                    ? l10n.loginHidePassword
                    : l10n.loginShowPassword,
                icon: Icon(
                  _isPasswordVisible
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                ),
              ),
            ),
            obscureText: !_isPasswordVisible,
            textInputAction: TextInputAction.done,
            onEditingComplete: _handleLogin,
            autofillHints: const [AutofillHints.password],
            readOnly: _isLoading,
            autovalidateMode: AutovalidateMode.onUserInteraction,
            validator: (value) {
              if (value == null || value.isEmpty) {
                return l10n.loginPasswordRequired;
              }
              return null;
            },
          ),
          const SizedBox(height: 24),
          if (_errorMessage != null) ...[
            Text(
              _errorMessage!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 14,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
          ],
          FilledButton(
            onPressed: _isLoading ? null : _handleLogin,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: _isLoading
                  ? SizedBox(
                      height: 20,
                      width: 20,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    )
                  : Text(l10n.loginSignIn),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _handleLogin() async {
    if (_isLoading || !_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    // Navigation on success is driven by `HubEvents.loginCompleted` in the
    // app root; this form only reports failures.
    try {
      await Hub.login(
        homeserverUrl: widget.homeserverUrl,
        username: _usernameController.text.trim(),
        password: _passwordController.text,
        expectedUserId: widget.signInAgainAs,
      );
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = describeLoginError(
          context.l10n,
          context.l10n.loginFailed,
          error.code,
          signInAgainAs: widget.signInAgainAs,
        );
      });
    }
  }
}

/// Single sign-on login section, which opens the server's web UI in the
/// system browser. With OAuth 2.0 the server's own page offers the identity
/// providers, so their names are only a hint here. With `m.login.sso` the
/// choice is made here, with a button for each.
///
/// With [offersRegistration] the same login can start at the server's
/// registration: the account made there is signed in to when the browser
/// comes back, like one that existed before.
class _SsoLoginSection extends StatefulWidget {
  const _SsoLoginSection({
    required this.serverNameOrUrl,
    required this.usesOAuth,
    required this.identityProviders,
    required this.offersRegistration,
    this.signInAgainAs,
  });

  final String serverNameOrUrl;
  final bool usesOAuth;
  final List<SsoIdentityProvider> identityProviders;
  final bool offersRegistration;
  final String? signInAgainAs;

  @override
  State<_SsoLoginSection> createState() => _SsoLoginSectionState();
}

class _SsoLoginSectionState extends State<_SsoLoginSection> {
  late final StreamSubscription _loginSubscription;
  late final StreamSubscription _finishingSubscription;
  bool _isLoading = false;
  String? _errorMessage;

  /// The browser came back: the attempt ends by itself and can't be left.
  bool _isFinishing = false;

  /// Stands for the start in flight, which giving up clears: the answer then
  /// comes for nobody and its attempt is aborted.
  Object? _starting;

  /// The attempt waiting for the browser.
  int? _attempt;

  /// The provider of the attempt in progress, for its button to show it.
  SsoIdentityProvider? _chosenProvider;

  /// Whether the attempt in progress started at the registration.
  bool _isCreatingAccount = false;

  @override
  void initState() {
    super.initState();
    // The login completes out of band (browser redirect), so failures arrive
    // as events rather than as the result of `Hub.oauthLogin`.
    _loginSubscription = HubEvents.loginCompleted.listen((result) {
      final attempt = result.attempt;
      if (result.success || attempt == null || attempt != _attempt) return;
      _attempt = null;
      setState(() {
        _isLoading = false;
        _isFinishing = false;
        _errorMessage = describeLoginError(
          context.l10n,
          context.l10n.loginFailed,
          result.errorCode,
          signInAgainAs: widget.signInAgainAs,
        );
      });
    });
    _finishingSubscription = HubEvents.browserLoginFinishing.listen((attempt) {
      if (attempt != _attempt) return;
      setState(() => _isFinishing = true);
      _closeSystemSession();
    });
  }

  @override
  void dispose() {
    _loginSubscription.cancel();
    _finishingSubscription.cancel();
    if (!_isFinishing) _abandonAttempt();
    super.dispose();
  }

  void _abandonAttempt() {
    _starting = null;
    final attempt = _attempt;
    _attempt = null;
    if (attempt != null) unawaited(Hub.oauthAbortLogin(attempt));
  }

  void _openAuthUrl(BrowserLoginUrl response) {
    if (defaultTargetPlatform
        case TargetPlatform.android || TargetPlatform.iOS) {
      unawaited(_signInWithSystemSession(response));
    } else {
      unawaited(_launchInBrowser(response));
    }
  }

  /// The page a mobile system opens ends with the redirect it brings back
  /// itself, with the user closing it, or, when the redirect went to an
  /// address Rust listens on, with [_closeSystemSession].
  Future<void> _signInWithSystemSession(BrowserLoginUrl response) async {
    final l10n = context.l10n;
    final redirectUri = response.redirectUri;
    final redirectState = response.redirectState;
    final String? redirect;
    try {
      redirect = await BrowserSignIn.open(
        url: response.authUrl,
        callback: redirectUri != null && redirectState != null
            ? BrowserSignInCallback(uri: redirectUri, state: redirectState)
            : null,
        notice: BrowserSignInNotice(
          channel: l10n.loginNotificationChannel,
          title: l10n.loginWaitingForBrowser,
        ),
      );
    } on BrowserSignInException {
      if (_isWaitingFor(response)) {
        _giveUp(errorMessage: l10n.loginBrowserLaunchFailed);
      }
      return;
    }
    if (redirect != null) {
      // An attempt given up meanwhile is gone in Rust, which then drops this.
      unawaited(Hub.oauthRedirect(response.attempt, redirect));
    } else if (_isWaitingFor(response)) {
      _giveUp();
    }
  }

  /// A page that came back to Rust is still in front of the app.
  void _closeSystemSession() {
    if (defaultTargetPlatform
        case TargetPlatform.android || TargetPlatform.iOS) {
      unawaited(BrowserSignIn.close().catchError((Object _) {}));
    }
  }

  bool _isWaitingFor(BrowserLoginUrl response) =>
      mounted && _attempt == response.attempt && !_isFinishing;

  Future<void> _launchInBrowser(BrowserLoginUrl response) async {
    final launchFailed = context.l10n.loginBrowserLaunchFailed;
    var launched = false;
    try {
      launched = await launchUrl(
        Uri.parse(response.authUrl),
        mode: LaunchMode.externalApplication,
      );
    } on PlatformException {
      launched = false;
    }
    if (!launched && _isWaitingFor(response)) {
      _giveUp(errorMessage: launchFailed);
    }
  }

  void _giveUp({String? errorMessage}) {
    _abandonAttempt();
    setState(() {
      _isLoading = false;
      _errorMessage = errorMessage;
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return PopScope(
      canPop: !_isFinishing,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.loginSsoSection,
            style: Theme.of(context).textTheme.titleMedium
                ?.copyWith(fontWeight: FontWeight.bold),
          ),
          if (widget.usesOAuth && widget.identityProviders.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              widget.identityProviders
                  .map((p) => p.name)
                  .join(l10n.loginListSeparator),
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 16),
          if (_errorMessage != null) ...[
            Text(
              _errorMessage!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 14,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 16),
          ],
          if (widget.usesOAuth || widget.identityProviders.isEmpty)
            _SsoButton(
              label: l10n.loginContinueWithSso,
              icon: const Icon(Icons.login),
              waitingLabel: _isLoading && !_isCreatingAccount
                  ? _waitingLabel(l10n)
                  : null,
              onPressed: _isLoading ? null : _handleSsoLogin,
            )
          else
            for (final (index, provider)
                in widget.identityProviders.indexed) ...[
              if (index > 0) const SizedBox(height: 8),
              _SsoButton(
                label: l10n.loginContinueWithProvider(provider.name),
                icon: _ProviderIcon(
                  homeserverUrl: widget.serverNameOrUrl,
                  mxcUri: provider.icon,
                ),
                waitingLabel: _isLoading && identical(provider, _chosenProvider)
                    ? _waitingLabel(l10n)
                    : null,
                onPressed: _isLoading
                    ? null
                    : () => _handleSsoLogin(provider: provider),
              ),
            ],
          if (widget.offersRegistration) ...[
            const SizedBox(height: 8),
            _SsoButton(
              label: l10n.loginCreateAccount,
              icon: const Icon(Icons.person_add_outlined),
              isSecondary: true,
              waitingLabel: _isLoading && _isCreatingAccount
                  ? _waitingLabel(l10n)
                  : null,
              onPressed: _isLoading
                  ? null
                  : () => _handleSsoLogin(createAccount: true),
            ),
          ],
          if (_isLoading && !_isFinishing) ...[
            const SizedBox(height: 12),
            Text(
              l10n.loginCompleteInBrowser,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            TextButton(onPressed: _giveUp, child: Text(l10n.cancel)),
          ],
        ],
      ),
    );
  }

  String _waitingLabel(AppLocalizations l10n) =>
      _isFinishing ? l10n.loginFinishing : l10n.loginWaitingForBrowser;

  Future<void> _handleSsoLogin({
    SsoIdentityProvider? provider,
    bool createAccount = false,
  }) async {
    final l10n = context.l10n;
    final starting = _starting = Object();
    setState(() {
      _chosenProvider = provider;
      _isCreatingAccount = createAccount;
      _isLoading = true;
      _errorMessage = null;
    });

    try {
      final callbackPage = BrowserLoginPage(
        finishingTitle: l10n.loginFinishing,
        successTitle: l10n.loginBrowserSuccessTitle,
        successMessage: l10n.loginBrowserSuccessMessage,
        failureTitle: l10n.loginBrowserFailureTitle,
        failureMessage: l10n.loginBrowserFailureMessage,
      );
      final response = widget.usesOAuth
          ? await Hub.oauthLogin(
              widget.serverNameOrUrl,
              expectedUserId: widget.signInAgainAs,
              createAccount: createAccount,
              callbackPage: callbackPage,
            )
          : await Hub.ssoLogin(
              widget.serverNameOrUrl,
              idpId: provider?.id,
              expectedUserId: widget.signInAgainAs,
              callbackPage: callbackPage,
            );
      if (!identical(starting, _starting)) {
        unawaited(Hub.oauthAbortLogin(response.attempt));
        return;
      }
      _starting = null;
      _attempt = response.attempt;
      _openAuthUrl(response);
    } on HubException catch (error) {
      if (!identical(starting, _starting)) return;
      _starting = null;
      setState(() {
        _isLoading = false;
        _errorMessage = describeLoginError(
          context.l10n,
          context.l10n.loginFailed,
          error.code,
          signInAgainAs: widget.signInAgainAs,
        );
      });
    }
  }
}

/// Starts a browser login, or shows that one is under way.
class _SsoButton extends StatelessWidget {
  const _SsoButton({
    required this.label,
    required this.icon,
    required this.waitingLabel,
    required this.onPressed,
    this.isSecondary = false,
  });

  final String label;
  final Widget icon;

  /// Stands back behind the buttons next to it.
  final bool isSecondary;

  /// What it says instead of [label] while its login is under way.
  final String? waitingLabel;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final shownIcon = waitingLabel != null
        ? SizedBox(
            height: 18,
            width: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          )
        : icon;
    final shownLabel = Text(waitingLabel ?? label);
    return isSecondary
        ? OutlinedButton.icon(
            onPressed: onPressed,
            icon: shownIcon,
            label: shownLabel,
          )
        : FilledButton.tonalIcon(
            onPressed: onPressed,
            icon: shownIcon,
            label: shownLabel,
          );
  }
}

/// The icon a server gives an identity provider, or a generic one for a
/// provider without any and until the server's has arrived.
class _ProviderIcon extends StatefulWidget {
  const _ProviderIcon({required this.homeserverUrl, required this.mxcUri});

  final String homeserverUrl;
  final String? mxcUri;

  @override
  State<_ProviderIcon> createState() => _ProviderIconState();
}

class _ProviderIconState extends State<_ProviderIcon> {
  late final Future<Uint8List?> _icon = switch (widget.mxcUri) {
    final mxcUri? => Hub.ssoProviderIcon(
      homeserverUrl: widget.homeserverUrl,
      mxcUri: mxcUri,
    ).catchError((Object _) => null),
    null => Future.value(),
  };

  @override
  Widget build(BuildContext context) {
    const fallback = Icon(Icons.login);
    return FutureBuilder(
      future: _icon,
      builder: (context, snapshot) => switch (snapshot.data) {
        final bytes? => Image.memory(
          bytes,
          width: 18,
          height: 18,
          errorBuilder: (_, _, _) => fallback,
        ),
        null => fallback,
      },
    );
  }
}

/// The part of [userId] a login on its own server goes by.
String _localpartOf(String userId) {
  final separator = userId.indexOf(':');
  return separator > 0 ? userId.substring(1, separator) : userId;
}

/// The login form's wording for a failed probe or login attempt.
@visibleForTesting
String describeLoginError(
  AppLocalizations l10n,
  String action,
  HubErrorCode? code, {
  String? signInAgainAs,
}) {
  return switch (code) {
    HubErrorCode.wrongAccount when signInAgainAs != null =>
      l10n.loginWrongAccount(signInAgainAs),
    HubErrorCode.wrongAccount => l10n.errorWrongAccount,
    HubErrorCode.incorrectPassword => l10n.loginIncorrectCredentials,
    HubErrorCode.forbidden => l10n.loginServerRefused,
    HubErrorCode.userDeactivated => l10n.errorUserDeactivated,
    HubErrorCode.userLocked => l10n.errorUserLocked,
    HubErrorCode.loginCancelled => l10n.errorLoginCancelled,
    HubErrorCode.unsupported => l10n.loginSlidingSyncUnsupported,
    HubErrorCode.accountExists => l10n.errorAccountExists,
    HubErrorCode.refreshTokensRequired => l10n.errorRefreshTokensRequired,
    HubErrorCode.invalidServerAddress => l10n.errorInvalidServerAddress,
    HubErrorCode.serverNotFound => l10n.errorServerNotFound,
    HubErrorCode.notMatrixServer => l10n.errorNotMatrixServer,
    _ => hubErrorCodeMessage(l10n, action, code),
  };
}
