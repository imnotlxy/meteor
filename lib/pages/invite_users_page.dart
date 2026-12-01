import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';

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
  Timer? _searchDebounce;
  final _search = userSearchController();
  final Set<String> _pendingUserIds = <String>{};
  final Set<String> _invitedUserIds = <String>{};

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged(String value) {
    _search.reset(isLoading: value.trim().isNotEmpty);
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      _sendSearchRequest,
    );
  }

  void _sendSearchRequest() {
    final query = _searchController.text.trim();
    if (query.isEmpty) {
      _search.reset();
      return;
    }
    _search.search(
      directory: (cancellation) =>
          Hub.searchDirectChatUsers(query, cancellation: cancellation),
      lookup: () => Hub.lookupDirectChatUser(query),
    );
  }

  Future<void> _inviteUser(DirectChatUserEntry user) async {
    if (_pendingUserIds.contains(user.mxid) ||
        _invitedUserIds.contains(user.mxid)) {
      return;
    }

    setState(() {
      _pendingUserIds.add(user.mxid);
    });
    HubException? error;
    try {
      await Hub.inviteUserToRoom(widget.roomId, user.mxid);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) return;
    setState(() {
      _pendingUserIds.remove(user.mxid);
      if (error == null) {
        _invitedUserIds.add(user.mxid);
      }
    });
    if (error != null) {
      if (error.code != HubErrorCode.sessionEnded) {
        showHubErrorSnackBar(
          context,
          context.l10n.inviteFailed(user.mxid),
          error,
          kind: ErrorVisibility.essential,
        );
      }
      return;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(context.l10n.inviteSentTo(user.mxid))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.inviteToRoomTitle(widget.roomName))),
      body: ContentWidth(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              SearchBar(
                controller: _searchController,
                onChanged: _onSearchChanged,
                hintText: l10n.inviteSearchHint,
                leading: const Icon(Icons.search),
                trailing: [
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: l10n.clearSearch,
                    onPressed: () {
                      _searchController.clear();
                      _onSearchChanged('');
                    },
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Expanded(
                child: ListenableBuilder(
                  listenable: _search,
                  builder: (context, _) =>
                      LoadingTransition(child: _buildResults()),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResults() {
    final results = _search.items;
    final error = _search.error;
    if (results.isEmpty && _search.isLoading && error == null) {
      return const DelayedProgressIndicator();
    }

    if (error == null && results.isEmpty) {
      return const _EmptyInviteSearchState();
    }

    return Column(
      children: [
        if (_search.isLoading) const LinearProgressIndicator(),
        if (error != null) ...[
          DirectorySearchError(
            error: error,
            onRetry: () => _search.retry(_sendSearchRequest),
          ),
          const SizedBox(height: 8),
        ],
        Expanded(child: _buildResultList(results)),
      ],
    );
  }

  Widget _buildResultList(List<DirectChatUserEntry> results) {
    return ListView.separated(
      itemCount: results.length,
      separatorBuilder: (context, index) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final user = results[index];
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
        context.l10n.inviteSearchEmpty,
        textAlign: TextAlign.center,
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: colorScheme.onSurfaceVariant),
      ),
    );
  }
}
