import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// New direct chat page backed by Matrix user directory search and DM creation.
class NewDirectChatPage extends StatefulWidget {
  const NewDirectChatPage({super.key});

  @override
  State<NewDirectChatPage> createState() => _NewDirectChatPageState();
}

class _NewDirectChatPageState extends State<NewDirectChatPage> {
  String _query = '';
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _items = const [];
  bool _isLoading = false;
  String? _pendingUserId;

  bool get _isCreating => _pendingUserId != null;

  @override
  void dispose() {
    _searchDebounce?.cancel();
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

  Future<void> _sendRequest() async {
    final query = _query.trim();
    if (query.isEmpty) {
      setState(() {
        _items = const [];
        _isLoading = false;
      });
      return;
    }
    final List<DirectChatUserEntry> items;
    try {
      items = await Hub.searchDirectChatUsers(query);
    } on HubException {
      return;
    }
    if (!mounted || query != _query.trim()) {
      return;
    }
    setState(() {
      _items = items;
      _isLoading = false;
    });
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
      showErrorSnackBar(
        context,
        context.l10n.newDirectChatCreateFailed,
        details: error.message,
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
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            SearchBar(
              enabled: !_isCreating,
              onChanged: _onQueryChanged,
              leading: const Icon(Icons.search),
              hintText: l10n.directChatSearchHint,
            ),
            const SizedBox(height: 16),
            Expanded(child: _buildResults(l10n)),
          ],
        ),
      ),
    );
  }

  Widget _buildResults(AppLocalizations l10n) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_query.trim().isEmpty) {
      return Center(child: Text(l10n.directChatSearchPrompt));
    }

    if (_items.isEmpty) {
      return Center(child: Text(l10n.directChatNoUsersFound));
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
