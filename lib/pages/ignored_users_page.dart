import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Lists account-wide ignored Matrix users and allows restoring them.
class IgnoredUsersPage extends StatefulWidget {
  const IgnoredUsersPage({super.key});

  @override
  State<IgnoredUsersPage> createState() => _IgnoredUsersPageState();
}

class _IgnoredUsersPageState extends State<IgnoredUsersPage> {
  late final StreamSubscription _ignoredUsersSubscription;
  late final StreamSubscription _setUserIgnoredSubscription;
  List<String> _userIds = const [];
  final Set<String> _pendingUserIds = {};
  bool _isLoading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ignoredUsersSubscription = IgnoredUsersResponse.rustSignalStream.listen(
      _handleIgnoredUsersResponse,
    );
    _setUserIgnoredSubscription = SetUserIgnoredResponse.rustSignalStream
        .listen(_handleSetUserIgnoredResponse);
    _requestIgnoredUsers();
  }

  @override
  void dispose() {
    _ignoredUsersSubscription.cancel();
    _setUserIgnoredSubscription.cancel();
    super.dispose();
  }

  void _handleIgnoredUsersResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted) {
      return;
    }

    setState(() {
      _isLoading = false;
      _error = response.success
          ? null
          : response.error ?? 'Failed to load blocked users';
      if (response.success) {
        _userIds = List<String>.from(response.userIds)..sort();
      }
    });
  }

  void _handleSetUserIgnoredResponse(dynamic signalPack) {
    final response = signalPack.message;
    if (!mounted || !_pendingUserIds.contains(response.userId)) {
      return;
    }

    setState(() {
      _pendingUserIds.remove(response.userId);
      if (response.success && !response.ignored) {
        _userIds = _userIds
            .where((userId) => userId != response.userId)
            .toList(growable: false);
      }
    });

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          response.success
              ? 'User unblocked'
              : response.error ?? 'Failed to unblock user',
        ),
      ),
    );
  }

  void _requestIgnoredUsers() {
    setState(() {
      _isLoading = true;
      _error = null;
    });
    RequestIgnoredUsers().sendSignalToRust();
  }

  void _unblock(String userId) {
    if (_pendingUserIds.contains(userId)) {
      return;
    }
    setState(() {
      _pendingUserIds.add(userId);
    });
    SetUserIgnoredRequest(userId: userId, ignored: false).sendSignalToRust();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Blocked users'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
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
                label: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    if (_userIds.isEmpty) {
      return const Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.person_off_outlined, size: 52),
              SizedBox(height: 14),
              Text('No blocked users'),
              SizedBox(height: 6),
              Text(
                'Users you block from their profile will appear here.',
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
                  child: const Text('Unblock'),
                ),
        );
      },
    );
  }
}
