import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Lists account-wide ignored Matrix users and allows restoring them.
class IgnoredUsersPage extends StatefulWidget {
  const IgnoredUsersPage({super.key});

  @override
  State<IgnoredUsersPage> createState() => _IgnoredUsersPageState();
}

class _IgnoredUsersPageState extends State<IgnoredUsersPage> {
  late final StreamSubscription _ignoredUsersSubscription;
  List<String> _userIds = const [];
  final Set<String> _pendingUserIds = {};
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    // Server-side changes (e.g. from another device) arrive as events.
    _ignoredUsersSubscription = HubEvents.ignoredUsers.listen(_applyUserIds);
    _requestIgnoredUsers();
  }

  @override
  void dispose() {
    _ignoredUsersSubscription.cancel();
    super.dispose();
  }

  void _applyUserIds(List<String> userIds) {
    if (!mounted) {
      return;
    }
    setState(() {
      _isLoading = false;
      _error = null;
      _userIds = List<String>.from(userIds)..sort();
    });
  }

  Future<void> _requestIgnoredUsers() async {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    try {
      _applyUserIds(await Hub.ignoredUsers());
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _error = hubErrorMessage(
          context.l10n,
          context.l10n.ignoredUsersLoadFailed,
          error,
        );
      });
    }
  }

  Future<void> _unblock(String userId) async {
    if (_pendingUserIds.contains(userId)) {
      return;
    }
    setState(() {
      _pendingUserIds.add(userId);
    });
    HubException? error;
    try {
      await Hub.setUserIgnored(userId, false);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _pendingUserIds.remove(userId);
      if (error == null) {
        _userIds = _userIds
            .where((candidate) => candidate != userId)
            .toList(growable: false);
      }
    });
    if (error != null) {
      showHubErrorSnackBar(
        context,
        context.l10n.ignoredUsersUnblockFailed,
        error,
      );
      return;
    }
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.l10n.ignoredUsersUnblocked)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(context.l10n.ignoredUsersTitle),
        actions: [
          IconButton(
            tooltip: context.l10n.ignoredUsersRefresh,
            onPressed: _isLoading ? null : _requestIgnoredUsers,
            icon: const Icon(Icons.refresh_rounded),
          ),
        ],
      ),
      body: _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded, size: 44),
              const SizedBox(height: 12),
              Text(error, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton.icon(
                onPressed: _requestIgnoredUsers,
                icon: const Icon(Icons.refresh_rounded),
                label: Text(context.l10n.retry),
              ),
            ],
          ),
        ),
      );
    }

    if (_userIds.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.person_off_outlined, size: 52),
              const SizedBox(height: 14),
              Text(context.l10n.ignoredUsersEmpty),
              const SizedBox(height: 6),
              Text(
                context.l10n.ignoredUsersEmptyDescription,
                textAlign: TextAlign.center,
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.symmetric(vertical: 8),
      itemCount: _userIds.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final userId = _userIds[index];
        final isPending = _pendingUserIds.contains(userId);
        return ListTile(
          leading: const CircleAvatar(child: Icon(Icons.person_outline)),
          title: Text(userId),
          trailing: isPending
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : TextButton(
                  onPressed: () => _unblock(userId),
                  child: Text(context.l10n.ignoredUsersUnblock),
                ),
        );
      },
    );
  }
}
