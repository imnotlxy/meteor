import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/focus_return.dart';

/// New direct chat page backed by Matrix user directory search and DM creation.
class NewDirectChatPage extends StatefulWidget {
  @visibleForTesting
  final Future<List<DirectChatUserEntry>> Function(
    String query, {
    CommandCancellation? cancellation,
  })
  searchUsers;

  @visibleForTesting
  final Future<DirectChatUserEntry?> Function(String query) lookupUser;

  NewDirectChatPage({
    super.key,
    Future<List<DirectChatUserEntry>> Function(
      String query, {
      CommandCancellation? cancellation,
    })?
    searchUsers,
    Future<DirectChatUserEntry?> Function(String query)? lookupUser,
  }) : searchUsers = searchUsers ?? Hub.searchDirectChatUsers,
       lookupUser = lookupUser ?? Hub.lookupDirectChatUser;

  @override
  State<NewDirectChatPage> createState() => _NewDirectChatPageState();
}

class _NewDirectChatPageState extends State<NewDirectChatPage> {
  String _query = '';
  Timer? _searchDebounce;
  final _search = userSearchController();
  String? _pendingUserId;

  bool get _isCreating => _pendingUserId != null;

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    setState(() => _query = value);
    _search.reset(isLoading: value.trim().isNotEmpty);
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), _sendRequest);
  }

  void _sendRequest() {
    final query = _query.trim();
    if (query.isEmpty) {
      _search.reset();
      return;
    }
    _search.search(
      directory: (cancellation) =>
          widget.searchUsers(query, cancellation: cancellation),
      lookup: () => widget.lookupUser(query),
    );
  }

  Future<void> _createDirectChat(DirectChatUserEntry user) async {
    if (_isCreating) {
      return;
    }

    setState(() {
      _pendingUserId = user.mxid;
    });
    final String roomId;
    try {
      roomId = await Hub.createDirectChat(user.mxid);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _pendingUserId = null;
      });
      showHubErrorSnackBar(
        context,
        context.l10n.newDirectChatCreateFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _pendingUserId = null;
    });
    Navigator.of(context).pop(roomId);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.directChatTitle)),
      body: ContentWidth(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            children: [
              FocusReturn(
                busy: _isCreating,
                child: SearchBar(
                  enabled: !_isCreating,
                  onChanged: _onQueryChanged,
                  leading: const Icon(Icons.search),
                  hintText: l10n.directChatSearchHint,
                ),
              ),
              const SizedBox(height: 16),
              Expanded(
                child: ListenableBuilder(
                  listenable: _search,
                  builder: (context, _) =>
                      LoadingTransition(child: _buildResults(l10n)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildResults(AppLocalizations l10n) {
    if (_query.trim().isEmpty) {
      return Center(child: Text(l10n.directChatSearchPrompt));
    }

    final items = _search.items;
    final error = _search.error;
    if (items.isEmpty && _search.isLoading && error == null) {
      return const DelayedProgressIndicator();
    }
    if (error == null && items.isEmpty) {
      return Center(child: Text(l10n.directChatNoUsersFound));
    }

    return Column(
      children: [
        if (_search.isLoading) const LinearProgressIndicator(),
        if (error != null) ...[
          DirectorySearchError(
            error: error,
            onRetry: () => _search.retry(_sendRequest),
          ),
          const SizedBox(height: 8),
        ],
        Expanded(
          child: ListView.separated(
            itemCount: items.length,
            separatorBuilder: (context, index) => const Divider(height: 1),
            itemBuilder: (context, index) => _DirectChatUserTile(
              user: items[index],
              isPending: _pendingUserId == items[index].mxid,
              onTap: _isCreating ? null : () => _createDirectChat(items[index]),
            ),
          ),
        ),
      ],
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
      leading: Avatar(
        name: user.displayName,
        avatarUrl: user.avatarUrl,
        radius: 20,
      ),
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
