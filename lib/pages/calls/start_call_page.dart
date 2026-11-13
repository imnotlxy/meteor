// Picks whom to call: one of the user's chats, or someone found in the user
// directory, whose direct chat the call then goes on in, made first if there
// is none yet.
import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// The room a call is to start in, and whether with the camera.
typedef CallTarget = ({String roomId, bool video});

/// Pops with the [CallTarget] the user picked.
class StartCallPage extends StatefulWidget {
  /// The user's chats, in the order the room list shows them.
  final List<RoomSummary> rooms;

  @visibleForTesting
  final Future<List<DirectChatUserEntry>> Function(
    String query, {
    CommandCancellation? cancellation,
  })
  searchUsers;

  @visibleForTesting
  final Future<DirectChatUserEntry?> Function(String query) lookupUser;

  /// The direct chat with the user, made when there is none.
  @visibleForTesting
  final Future<String> Function(String userId) directChatWith;

  StartCallPage({
    super.key,
    required this.rooms,
    Future<List<DirectChatUserEntry>> Function(
      String query, {
      CommandCancellation? cancellation,
    })?
    searchUsers,
    Future<DirectChatUserEntry?> Function(String query)? lookupUser,
    Future<String> Function(String userId)? directChatWith,
  }) : searchUsers = searchUsers ?? Hub.searchDirectChatUsers,
       lookupUser = lookupUser ?? Hub.lookupDirectChatUser,
       directChatWith = directChatWith ?? Hub.createDirectChat;

  @override
  State<StartCallPage> createState() => _StartCallPageState();
}

class _StartCallPageState extends State<StartCallPage> {
  String _query = '';
  Timer? _searchDebounce;
  final _search = userSearchController();
  String? _pendingUserId;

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

  void _callIn(String roomId, {required bool video}) {
    Navigator.of(context).pop<CallTarget>((roomId: roomId, video: video));
  }

  Future<void> _call(DirectChatUserEntry user, {required bool video}) async {
    if (_pendingUserId != null) return;
    setState(() => _pendingUserId = user.mxid);
    final String roomId;
    try {
      roomId = await widget.directChatWith(user.mxid);
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() => _pendingUserId = null);
      showHubErrorSnackBar(
        context,
        context.l10n.startCallFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (!mounted) return;
    _callIn(roomId, video: video);
  }

  List<RoomSummary> get _matchingRooms {
    final query = _query.trim().toLowerCase();
    return [
      for (final room in widget.rooms)
        if (!room.isSpace &&
            !room.isInvited &&
            (query.isEmpty || room.name.toLowerCase().contains(query)))
          room,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(title: Text(l10n.callsStartCall)),
      body: ContentWidth(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
              child: SearchBar(
                autoFocus: true,
                enabled: _pendingUserId == null,
                onChanged: _onQueryChanged,
                leading: const Icon(Icons.search),
                hintText: l10n.startCallSearchHint,
              ),
            ),
            Expanded(
              child: ListenableBuilder(
                listenable: _search,
                builder: (context, _) => _buildResults(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResults(BuildContext context) {
    final l10n = context.l10n;
    final rooms = _matchingRooms;
    final isSearching = _query.trim().isNotEmpty;
    final people = isSearching ? _search.items : const <DirectChatUserEntry>[];
    final error = isSearching ? _search.error : null;
    final isBusy = _pendingUserId != null;

    return ListView(
      children: [
        if (!isSearching)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
            child: Text(
              l10n.startCallPrompt,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        if (isSearching) ...[
          _SectionLabel(l10n.startCallPeople),
          if (_search.isLoading) const LinearProgressIndicator(),
          if (error != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: DirectorySearchError(
                error: error,
                onRetry: () => _search.retry(_sendRequest),
              ),
            ),
          if (!_search.isLoading && error == null && people.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
              child: Text(l10n.directChatNoUsersFound),
            ),
          for (final user in people)
            _CallTargetTile(
              key: ValueKey(('user', user.mxid)),
              avatar: Avatar(
                name: user.displayName,
                avatarUrl: user.avatarUrl,
                radius: 20,
              ),
              title: user.displayName,
              subtitle: user.mxid,
              isPending: _pendingUserId == user.mxid,
              onCall: isBusy ? null : (video) => _call(user, video: video),
            ),
        ],
        if (rooms.isNotEmpty) ...[
          _SectionLabel(l10n.startCallChats),
          for (final room in rooms)
            _CallTargetTile(
              key: ValueKey(('room', room.id)),
              avatar: Avatar(
                name: room.name,
                avatarUrl: room.avatarUrl,
                roomId: room.id,
                presenceUserId: room.directUserId,
                radius: 20,
              ),
              title: room.name,
              isPending: false,
              onCall: isBusy ? null : (video) => _callIn(room.id, video: video),
            ),
        ],
      ],
    );
  }
}

class _SectionLabel extends StatelessWidget {
  final String text;

  const _SectionLabel(this.text);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 12, 20, 4),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

/// A chat or person to call, with a voice and a video button; the row
/// itself starts a voice call.
class _CallTargetTile extends StatelessWidget {
  final Widget avatar;
  final String title;
  final String? subtitle;
  final bool isPending;
  final void Function(bool video)? onCall;

  const _CallTargetTile({
    super.key,
    required this.avatar,
    required this.title,
    this.subtitle,
    required this.isPending,
    required this.onCall,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final onCall = this.onCall;
    final subtitle = this.subtitle;
    return ListTile(
      enabled: onCall != null || isPending,
      leading: avatar,
      title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: subtitle == null
          ? null
          : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
      trailing: isPending
          ? const SizedBox.square(
              dimension: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                IconButton(
                  tooltip: l10n.startCallVideo,
                  icon: const Icon(Icons.videocam_outlined),
                  onPressed: onCall == null ? null : () => onCall(true),
                ),
                IconButton(
                  tooltip: l10n.startCallVoice,
                  icon: const Icon(Icons.call_outlined),
                  onPressed: onCall == null ? null : () => onCall(false),
                ),
              ],
            ),
      onTap: onCall == null ? null : () => onCall(false),
    );
  }
}
