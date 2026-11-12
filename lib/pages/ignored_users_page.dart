import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/status_view.dart';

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
      body: LoadingTransition(child: _buildBody(context)),
    );
  }

  Widget _buildBody(BuildContext context) {
    if (_isLoading) {
      return const DelayedProgressIndicator();
    }

    final error = _error;
    if (error != null) {
      return StatusView.error(message: error, onRetry: _requestIgnoredUsers);
    }

    if (_userIds.isEmpty) {
      return StatusView(
        icon: Icons.person_off_outlined,
        title: context.l10n.ignoredUsersEmpty,
        message: context.l10n.ignoredUsersEmptyDescription,
      );
    }

    return ContentWidthPadding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      builder: (context, padding) => ListView.separated(
        padding: padding,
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
      ),
    );
  }
}
