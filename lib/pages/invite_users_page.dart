import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Lets room members search Matrix users and invite them to an existing room.
class InviteUsersPage extends StatefulWidget {
  final String roomId;
  final String roomName;

  const InviteUsersPage({
    super.key,
    required this.roomId,
    required this.roomName,
  });

  @override
  State<InviteUsersPage> createState() => _InviteUsersPageState();
}

class _InviteUsersPageState extends State<InviteUsersPage> {
  final TextEditingController _searchController = TextEditingController();
  late final StreamSubscription _usersSubscription;
  late final StreamSubscription _inviteSubscription;
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _results = const [];
  final Set<String> _pendingUserIds = <String>{};
  final Set<String> _invitedUserIds = <String>{};
  bool _isSearching = false;

  @override
  void initState() {
    super.initState();
    _usersSubscription = DirectChatUsersResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.query != _searchController.text.trim()) {
        return;
      }

      setState(() {
        _results = response.toUiModels();
        _isSearching = false;
      });
    });
    _inviteSubscription = InviteUserToRoomResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.roomId != widget.roomId) {
        return;
      }

      setState(() {
        _pendingUserIds.remove(response.userId);
        if (response.success) {
          _invitedUserIds.add(response.userId);
        }
      });

      final message = response.success
          ? 'Invite sent to ${response.userId}'
          : response.error ?? 'Failed to invite ${response.userId}';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _usersSubscription.cancel();
    _inviteSubscription.cancel();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    setState(() {
      _isSearching = value.trim().isNotEmpty;
    });
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      _sendSearchRequest,
    );
  }

  void _sendSearchRequest() {
    final query = _searchController.text.trim();
    if (query.isEmpty) {
      setState(() {
        _results = const [];
        _isSearching = false;
      });
      return;
    }

    RequestDirectChatUsers(query: query).sendSignalToRust();
  }

  void _inviteUser(DirectChatUserEntry user) {
    if (_pendingUserIds.contains(user.mxid) ||
        _invitedUserIds.contains(user.mxid)) {
      return;
    }

    setState(() {
      _pendingUserIds.add(user.mxid);
    });
    InviteUserToRoomRequest(
      roomId: widget.roomId,
      userId: user.mxid,
    ).sendSignalToRust();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('Invite to ${widget.roomName}')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            SearchBar(
              controller: _searchController,
              onChanged: _onSearchChanged,
              hintText: '@user:example.com or display name',
              leading: const Icon(Icons.search),
              trailing: [
                IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: 'Clear search',
                  onPressed: () {
                    _searchController.clear();
                    _onSearchChanged('');
                  },
                ),
              ],
            ),
            const SizedBox(height: 16),
            Expanded(child: _buildResults()),
          ],
        ),
      ),
    );
  }

  Widget _buildResults() {
    if (_isSearching) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_results.isEmpty) {
      return const _EmptyInviteSearchState();
    }

    return ListView.separated(
      itemCount: _results.length,
      separatorBuilder: (context, index) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final user = _results[index];
        final isPending = _pendingUserIds.contains(user.mxid);
        final isInvited = _invitedUserIds.contains(user.mxid);
        return ListTile(
          leading: const CircleAvatar(child: Icon(Icons.person_outline)),
          title: Text(user.displayName),
          subtitle: Text(user.mxid),
          trailing: _InviteUserTrailing(
            isPending: isPending,
            isInvited: isInvited,
          ),
          onTap: isPending || isInvited ? null : () => _inviteUser(user),
        );
      },
    );
  }
}

class _InviteUserTrailing extends StatelessWidget {
  final bool isPending;
  final bool isInvited;

  const _InviteUserTrailing({required this.isPending, required this.isInvited});

  @override
  Widget build(BuildContext context) {
    if (isPending) {
      return const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    }

    if (isInvited) {
      return const Icon(Icons.check);
    }

    return const Icon(Icons.person_add_alt_1_outlined);
  }
}

class _EmptyInviteSearchState extends StatelessWidget {
  const _EmptyInviteSearchState();

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Center(
      child: Text(
        'Search for a Matrix user to invite.',
        textAlign: TextAlign.center,
        style: Theme.of(
          context,
        ).textTheme.bodyMedium?.copyWith(color: colorScheme.onSurfaceVariant),
      ),
    );
  }
}
