import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/login_page.dart';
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
  AccountProfile? _accountInfo;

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
        _accountInfo = signalPack.message.toUiModel();
      });
    });
    RequestAccountInfo().sendSignalToRust();
  }

  @override
  void dispose() {
    _accountSubscription.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        children: [
          _AccountHeader(accountInfo: _accountInfo),
          const Divider(),
          _buildSettingsSection(context),
          const Divider(),
          const _LogoutButton(),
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
            // TODO: Implement Encryption settings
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
}

class _AccountHeader extends StatelessWidget {
  final AccountProfile? accountInfo;

  const _AccountHeader({required this.accountInfo});

  void _copyToClipboard(BuildContext context, String text) {
    Clipboard.setData(ClipboardData(text: text));
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('ID copied to clipboard')));
  }

  @override
  Widget build(BuildContext context) {
    final matrixId = accountInfo?.matrixId ?? 'Loading...';
    final displayName = accountInfo?.displayName ?? 'Loading...';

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
  const _LogoutButton();

  Future<void> _showLogoutDialog(BuildContext context) async {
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

    if (confirm == true && context.mounted) {
      Navigator.of(context).pushAndRemoveUntil(
        MaterialPageRoute(builder: (context) => const LoginPage()),
        (route) => false,
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListTile(
      leading: Icon(Icons.logout, color: Theme.of(context).colorScheme.error),
      title: Text(
        'Logout',
        style: TextStyle(color: Theme.of(context).colorScheme.error),
      ),
      onTap: () => _showLogoutDialog(context),
    );
  }
}
