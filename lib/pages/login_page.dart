import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// The entry point for users to sign in to their Matrix account.
///
/// Implements a two-step flow: the user first enters a server name, then the
/// app probes the server for supported login methods and presents the
/// appropriate login UI on a separate page.
class LoginPage extends StatelessWidget {
  const LoginPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: const _ServerInputStep(),
            ),
          ),
        ),
      ),
    );
  }
}

class _Header extends StatelessWidget {
  const _Header();

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Icon(
          Icons.chat_bubble_outline,
          size: 64,
          color: Theme.of(context).colorScheme.primary,
        ),
        const SizedBox(height: 16),
        Text(
          'Meteor',
          style: Theme.of(
            context,
          ).textTheme.headlineLarge?.copyWith(fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        Text(
          'Sign in to your Matrix account',
          style: Theme.of(context).textTheme.bodyLarge?.copyWith(
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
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
            'or',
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
  const _ServerInputStep();

  @override
  State<_ServerInputStep> createState() => _ServerInputStepState();
}

class _ServerInputStepState extends State<_ServerInputStep> {
  final _formKey = GlobalKey<FormState>();
  final _serverController = TextEditingController();

  late final StreamSubscription _probeSubscription;
  bool _isProbing = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _probeSubscription = ProbeLoginTypesResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      final response = signalPack.message;
      if (!response.success) {
        setState(() {
          _isProbing = false;
          _errorMessage = response.error ?? 'Failed to probe server';
        });
        return;
      }
      setState(() {
        _isProbing = false;
        _errorMessage = null;
      });
      Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => _LoginMethodsPage(probeResult: response),
        ),
      );
    });
  }

  @override
  void dispose() {
    _probeSubscription.cancel();
    _serverController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const _Header(),
        const SizedBox(height: 48),
        Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _serverController,
                decoration: const InputDecoration(
                  labelText: 'Server Name or URL',
                  hintText: 'matrix.org',
                  prefixIcon: Icon(Icons.dns),
                ),
                keyboardType: TextInputType.url,
                autofillHints: const [AutofillHints.url],
                enabled: !_isProbing,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return 'Please enter a server name or URL';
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
                            color: Theme.of(context).colorScheme.onPrimary,
                          ),
                        )
                      : const Text('Continue'),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  void _handleProbe() {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isProbing = true;
      _errorMessage = null;
    });

    ProbeLoginTypesRequest(
      serverNameOrUrl: _serverController.text.trim(),
    ).sendSignalToRust();
  }
}

/// Step 2: displays the login methods supported by the probed server.
/// The content is organized based on the server's supported login types,
/// showing a password form, a single sign-on section, or both.
class _LoginMethodsPage extends StatelessWidget {
  const _LoginMethodsPage({required this.probeResult});

  final ProbeLoginTypesResponse probeResult;

  @override
  Widget build(BuildContext context) {
    // When the server marks SSO as oauth_aware_preferred, OAuth 2.0 aware
    // clients (like Meteor, which uses client.oauth()) must only offer SSO
    // and suppress the password form even if the server also supports it.
    final showPassword =
        probeResult.supportsPassword &&
        !probeResult.ssoOauthAwarePreferred;
    final showSso = probeResult.supportsSso;
    final hasAnyMethod = showPassword || showSso;

    return Scaffold(
      appBar: AppBar(title: const Text('Sign In')),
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
                        identityProviders:
                            probeResult.ssoIdentityProviders,
                      ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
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
          Icon(
            Icons.dns,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Server',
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
            'No supported login methods found',
            style: Theme.of(context).textTheme.titleMedium,
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 8),
          Text(
            'This server does not support password or single sign-on login.',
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
  const _PasswordLoginForm({required this.homeserverUrl});

  final String homeserverUrl;

  @override
  State<_PasswordLoginForm> createState() => _PasswordLoginFormState();
}

class _PasswordLoginFormState extends State<_PasswordLoginForm> {
  final _formKey = GlobalKey<FormState>();
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();

  late final StreamSubscription _loginSubscription;
  bool _isLoading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _loginSubscription = LoginResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        return;
      }
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = signalPack.message.error ?? 'Login failed';
      });
    });
  }

  @override
  void dispose() {
    _loginSubscription.cancel();
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Form(
      key: _formKey,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Password',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.bold,
            ),
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _usernameController,
            decoration: const InputDecoration(
              labelText: 'Username',
              hintText: 'alice',
              prefixIcon: Icon(Icons.person),
            ),
            autofillHints: const [AutofillHints.username],
            enabled: !_isLoading,
            validator: (value) {
              if (value == null || value.trim().isEmpty) {
                return 'Please enter your username';
              }
              return null;
            },
          ),
          const SizedBox(height: 16),
          TextFormField(
            controller: _passwordController,
            decoration: const InputDecoration(
              labelText: 'Password',
              prefixIcon: Icon(Icons.lock),
            ),
            obscureText: true,
            autofillHints: const [AutofillHints.password],
            enabled: !_isLoading,
            validator: (value) {
              if (value == null || value.isEmpty) {
                return 'Please enter your password';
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
                        color: Theme.of(context).colorScheme.onPrimary,
                      ),
                    )
                  : const Text('Sign In'),
            ),
          ),
        ],
      ),
    );
  }

  void _handleLogin() {
    if (!_formKey.currentState!.validate()) {
      return;
    }

    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    LoginRequest(
      homeserverUrl: widget.homeserverUrl,
      username: _usernameController.text.trim(),
      password: _passwordController.text,
    ).sendSignalToRust();
  }
}

/// Single sign-on login section. Uses the OAuth 2.0 flow which opens the
/// server's web UI in the system browser. When the server advertises
/// identity providers, their names are shown as a hint.
class _SsoLoginSection extends StatefulWidget {
  const _SsoLoginSection({
    required this.serverNameOrUrl,
    required this.identityProviders,
  });

  final String serverNameOrUrl;
  final List<SsoIdentityProvider> identityProviders;

  @override
  State<_SsoLoginSection> createState() => _SsoLoginSectionState();
}

class _SsoLoginSectionState extends State<_SsoLoginSection> {
  late final StreamSubscription _loginSubscription;
  late final StreamSubscription _oauthUrlSubscription;
  bool _isLoading = false;
  String? _errorMessage;

  @override
  void initState() {
    super.initState();
    _loginSubscription = LoginResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        return;
      }
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _errorMessage = signalPack.message.error ?? 'Login failed';
      });
    });
    _oauthUrlSubscription = OAuthLoginUrlResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) return;
      final response = signalPack.message;
      if (!response.success) {
        setState(() {
          _isLoading = false;
          _errorMessage = response.error ?? 'Failed to start OAuth login';
        });
        return;
      }
      final authUrl = response.authUrl;
      if (authUrl == null) return;
      if (Platform.isAndroid || Platform.isIOS) {
        final redirectUri = response.redirectUri;
        if (redirectUri == null) return;
        Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => _OAuthWebViewPage(
              authUrl: authUrl,
              redirectUri: redirectUri,
            ),
            fullscreenDialog: true,
          ),
        );
      } else {
        _launchUrl(authUrl);
      }
    });
  }

  @override
  void dispose() {
    _loginSubscription.cancel();
    _oauthUrlSubscription.cancel();
    super.dispose();
  }

  Future<void> _launchUrl(String url) async {
    final uri = Uri.parse(url);
    final launched = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!launched && mounted) {
      setState(() {
        _isLoading = false;
        _errorMessage = 'Could not open browser for OAuth login';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Single Sign-On',
          style: Theme.of(context).textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.bold,
          ),
        ),
        if (widget.identityProviders.isNotEmpty) ...[
          const SizedBox(height: 8),
          Text(
            widget.identityProviders.map((p) => p.name).join(', '),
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
        FilledButton.tonalIcon(
          onPressed: _isLoading ? null : _handleSsoLogin,
          icon: _isLoading
              ? SizedBox(
                  height: 18,
                  width: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                )
              : const Icon(Icons.login),
          label: Text(
            _isLoading ? 'Waiting for browser...' : 'Continue with Single Sign-On',
          ),
        ),
        if (_isLoading) ...[
          const SizedBox(height: 12),
          Text(
            'Complete the login in your browser, then return to Meteor.',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _cancelSsoLogin,
            child: const Text('Cancel'),
          ),
        ],
      ],
    );
  }

  void _handleSsoLogin() {
    setState(() {
      _isLoading = true;
      _errorMessage = null;
    });

    OAuthLoginRequest(
      serverNameOrUrl: widget.serverNameOrUrl,
    ).sendSignalToRust();
  }

  void _cancelSsoLogin() {
    OAuthAbortLoginRequest().sendSignalToRust();
    setState(() {
      _isLoading = false;
    });
  }
}

/// Full-screen in-app webview for completing OAuth 2.0 authentication on
/// mobile platforms. The navigation delegate intercepts the redirect to the
/// loopback URI, forwards it to Rust via [OAuthRedirectRequest], and closes
/// the page.
class _OAuthWebViewPage extends StatefulWidget {
  const _OAuthWebViewPage({required this.authUrl, required this.redirectUri});

  final String authUrl;
  final String redirectUri;

  @override
  State<_OAuthWebViewPage> createState() => _OAuthWebViewPageState();
}

class _OAuthWebViewPageState extends State<_OAuthWebViewPage> {
  late final WebViewController _controller;
  bool _redirectHandled = false;

  @override
  void initState() {
    super.initState();
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: (request) {
            if (!_redirectHandled && request.url.startsWith(widget.redirectUri)) {
              _redirectHandled = true;
              OAuthRedirectRequest(redirectUrl: request.url).sendSignalToRust();
              if (mounted) Navigator.of(context).pop();
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
        ),
      )
      ..loadRequest(Uri.parse(widget.authUrl));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.close),
          onPressed: () {
            OAuthAbortLoginRequest().sendSignalToRust();
            Navigator.of(context).pop();
          },
        ),
        title: const Text('Sign In'),
      ),
      body: WebViewWidget(controller: _controller),
    );
  }
}
