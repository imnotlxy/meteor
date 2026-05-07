import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/encryption_page.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

/// A full-screen settings page that displays user account information
/// and various application settings.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final StreamSubscription _accountSubscription;
  late final StreamSubscription _logoutSubscription;
  AccountProfile? _accountInfo;
  bool _hasLoadedAccountInfo = false;
  bool _isLoggingOut = false;

  @override
  void initState() {
    super.initState();
    _accountSubscription = AccountInfoResponse.rustSignalStream.listen((
      signalPack,
    ) {
      if (!mounted) {
        return;
      }

      setState(() {
        _hasLoadedAccountInfo = true;
        _accountInfo = signalPack.message.toUiModel();
      });
    });
    _logoutSubscription = LogoutResponse.rustSignalStream.listen((signalPack) {
      if (signalPack.message.success) {
        // Navigation is handled by main.dart; no-op here to avoid setState after dispose.
        return;
      }
      if (!mounted) return;
      setState(() {
        _isLoggingOut = false;
      });
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Logout failed')));
    });
    RequestAccountInfo().sendSignalToRust();
  }

  @override
  void dispose() {
    _accountSubscription.cancel();
    _logoutSubscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          _AccountHeader(
            accountInfo: _accountInfo,
            isLoading: !_hasLoadedAccountInfo,
          ),
          const Divider(),
          _buildSettingsSection(context),
          const Divider(),
          _LogoutButton(isLoading: _isLoggingOut, onLogout: _performLogout),
        ],
      ),
    );
  }

  Widget _buildSettingsSection(BuildContext context) {
    return Column(
      children: [
        _SettingsTile(
          icon: Icons.settings_outlined,
          title: 'General',
          onTap: () {
            // TODO: Implement General settings
          },
        ),
        _SettingsTile(
          icon: Icons.notifications_outlined,
          title: 'Notifications',
          onTap: () {
            // TODO: Implement Notifications settings
          },
        ),
        _SettingsTile(
          icon: Icons.lock_outline,
          title: 'Encryption',
          onTap: () {
            Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const EncryptionPage()));
          },
        ),
        _SettingsTile(
          icon: Icons.info_outline,
          title: 'About',
          onTap: () {
            // TODO: Implement About page
          },
        ),
      ],
    );
  }

  Future<void> _performLogout() async {
    final bool? confirm = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Logout'),
        content: const Text(
          'Are you sure you want to logout? Your local chat history will be cleared.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(
              'Logout',
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          ),
        ],
      ),
    );

    if (confirm == true && mounted) {
      setState(() {
        _isLoggingOut = true;
      });
      LogoutRequest().sendSignalToRust();
    }
  }
}

class _AccountHeader extends StatelessWidget {
  final AccountProfile? accountInfo;
  final bool isLoading;

  const _AccountHeader({required this.accountInfo, required this.isLoading});

  void _copyToClipboard(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('ID copied to clipboard')));
  }

  @override
  Widget build(BuildContext context) {
    final matrixId = switch ((isLoading, accountInfo)) {
      (true, _) => 'Loading...',
      (false, final AccountProfile info) => info.matrixId,
      (false, null) => 'Unavailable',
    };
    final displayName = switch ((isLoading, accountInfo)) {
      (true, _) => 'Loading...',
      (false, final AccountProfile info) => info.displayName,
      (false, null) => 'Account unavailable',
    };

    return Padding(
      padding: const EdgeInsets.all(16.0),
      child: Row(
        children: [
          Avatar(
            name: displayName,
            presenceState: PresenceState.online,
            radius: 32,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displayName,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        matrixId,
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: Theme.of(context).colorScheme.outline,
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.copy, size: 18),
                      onPressed: accountInfo == null
                          ? null
                          : () => _copyToClipboard(context, matrixId),
                      tooltip: 'Copy ID',
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _SettingsTile extends StatelessWidget {
  final IconData icon;
  final String title;
  final VoidCallback onTap;

  const _SettingsTile({
    required this.icon,
    required this.title,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

class _LogoutButton extends StatelessWidget {
  final bool isLoading;
  final VoidCallback onLogout;

  const _LogoutButton({required this.isLoading, required this.onLogout});

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(Icons.logout, color: Theme.of(context).colorScheme.error),
      title: Text(
        'Logout',
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
      trailing: isLoading
          ? const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : null,
      onTap: isLoading ? null : onLogout,
    );
  }
}
