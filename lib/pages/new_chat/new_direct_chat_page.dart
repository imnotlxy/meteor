import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// New direct chat page backed by Matrix user directory search and DM creation.
class NewDirectChatPage extends StatefulWidget {
  const NewDirectChatPage({super.key});

  @override
  State<NewDirectChatPage> createState() => _NewDirectChatPageState();
}

class _NewDirectChatPageState extends State<NewDirectChatPage> {
  String _query = '';
  late final StreamSubscription _usersSubscription;
  late final StreamSubscription _createDirectChatSubscription;
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _items = const [];
  bool _isLoading = false;
  String? _pendingUserId;

  bool get _isCreating => _pendingUserId != null;

  @override
  void initState() {
    super.initState();
    _usersSubscription = DirectChatUsersResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.query != _query.trim()) {
        return;
      }

      setState(() {
        _items = response.toUiModels();
        _isLoading = false;
      });
    });
    _createDirectChatSubscription = CreateDirectChatResponse.rustSignalStream
        .listen((signalPack) {
          final response = signalPack.message;
          if (!mounted || response.userId != _pendingUserId) {
            return;
          }

          setState(() {
            _pendingUserId = null;
          });

          if (!response.success) {
            final error = response.error ?? 'Failed to create direct chat';
            ScaffoldMessenger.of(
              context,
            ).showSnackBar(SnackBar(content: Text(error)));
            return;
          }

          RequestRoomList().sendSignalToRust();
          Navigator.of(context).pop(response.roomId);
        });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _usersSubscription.cancel();
    _createDirectChatSubscription.cancel();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    final query = value.trim();
    setState(() {
      _query = value;
      _isLoading = query.isNotEmpty;
    });
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), _sendRequest);
  }

  void _sendRequest() {
    final query = _query.trim();
    if (query.isEmpty) {
      setState(() {
        _items = const [];
        _isLoading = false;
      });
      return;
    }
    RequestDirectChatUsers(query: query).sendSignalToRust();
  }

  void _createDirectChat(DirectChatUserEntry user) {
    if (_isCreating) {
      return;
    }

    setState(() {
      _pendingUserId = user.mxid;
    });
    CreateDirectChatRequest(userId: user.mxid).sendSignalToRust();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('New Direct Chat')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              enabled: !_isCreating,
              onChanged: _onQueryChanged,
              decoration: const InputDecoration(
                labelText: 'Search user',
                hintText: '@user:example.com or display name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(child: _buildResults()),
          ],
        ),
      ),
    );
  }

  Widget _buildResults() {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_query.trim().isEmpty) {
      return const Center(
        child: Text('Search by Matrix ID or display name to start a DM.'),
      );
    }

    if (_items.isEmpty) {
      return const Center(child: Text('No users found.'));
    }

    return ListView.separated(
      itemCount: _items.length,
      separatorBuilder: (context, index) => const Divider(height: 1),
      itemBuilder: (context, index) => _DirectChatUserTile(
        user: _items[index],
        isPending: _pendingUserId == _items[index].mxid,
        onTap: _isCreating ? null : () => _createDirectChat(_items[index]),
      ),
    );
  }
}

class _DirectChatUserTile extends StatelessWidget {
  final DirectChatUserEntry user;
  final bool isPending;
  final VoidCallback? onTap;

  const _DirectChatUserTile({
    required this.user,
    required this.isPending,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      enabled: onTap != null || isPending,
      leading: const CircleAvatar(child: Icon(Icons.person_outline)),
      title: Text(user.displayName),
      subtitle: Text(user.mxid),
      trailing: isPending
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.chat_bubble_outline),
      onTap: onTap,
    );
  }
}
