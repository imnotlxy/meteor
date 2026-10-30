import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Discover page for finding public rooms and spaces from Matrix room
/// directories, or joining one by its address or ID.
///
/// Joining a space pops the page with the joined [SpaceRoom], so the caller
/// can show it in the spaces pane; joined rooms keep the page open.
class DiscoverPage extends StatefulWidget {
  /// Lists only spaces, for joining a space from the spaces pane.
  final bool spacesOnly;

  @visibleForTesting
  final Future<List<DiscoverRoomEntry>> Function({
    required String homeserver,
    required String query,
    required bool spacesOnly,
  })
  discoverRooms;

  @visibleForTesting
  final Future<DiscoverRoomEntry?> Function(String query) lookupRoomAddress;

  const DiscoverPage({
    super.key,
    this.spacesOnly = false,
    this.discoverRooms = Hub.discoverRooms,
    this.lookupRoomAddress = Hub.lookupRoomAddress,
  });

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  late final TextEditingController _homeserverController;
  late final TextEditingController _queryController;
  Timer? _debounce;
  late final FocusNode _homeserverFocusNode;
  final _search = roomSearchController();

  /// The inputs of the latest search; text field notifications without a
  /// change (focus, selection) must not restart it.
  (String, String)? _searchedInputs;
  final Set<String> _pendingJoinIdentifiers = <String>{};

  /// Room IDs and the addresses they were joined by; an entered address
  /// that could not be previewed has no room ID to match.
  final Set<String> _joinedIdentifiers = <String>{};
  bool _homeserverExpanded = false;

  @override
  void initState() {
    super.initState();
    _homeserverController = TextEditingController();
    _queryController = TextEditingController();
    _homeserverFocusNode = FocusNode()
      ..addListener(() {
        if (!_homeserverFocusNode.hasFocus) {
          setState(() => _homeserverExpanded = false);
        }
      });
    _homeserverController.addListener(_scheduleDiscoverRequest);
    _queryController.addListener(_scheduleDiscoverRequest);
    _sendDiscoverRequest();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    _homeserverFocusNode.dispose();
    _homeserverController.dispose();
    _queryController.dispose();
    super.dispose();
  }

  String _normalizedHomeserver() {
    return _homeserverController.text.trim();
  }

  (String, String) _inputs() =>
      (_normalizedHomeserver(), _queryController.text.trim());

  void _scheduleDiscoverRequest() {
    if (_inputs() == _searchedInputs) {
      return;
    }
    _searchedInputs = _inputs();
    _search.reset(isLoading: true);
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), _sendDiscoverRequest);
  }

  void _sendDiscoverRequest() {
    final (homeserver, query) = _searchedInputs = _inputs();
    _search.search(
      directory: () => widget.discoverRooms(
        homeserver: homeserver,
        query: query,
        spacesOnly: widget.spacesOnly,
      ),
      lookup: () => widget.lookupRoomAddress(query),
    );
  }

  Future<void> _joinRoom(DiscoverRoomEntry room) async {
    final identifier = _joinIdentifier(room);
    if (_pendingJoinIdentifiers.contains(identifier)) {
      return;
    }

    setState(() {
      _pendingJoinIdentifiers.add(identifier);
    });
    HubException? error;
    String? joinedRoomId;
    try {
      joinedRoomId = await Hub.joinDiscoveredRoom(identifier);
    } on HubException catch (exception) {
      error = exception;
    }
    if (!mounted) {
      return;
    }
    setState(() {
      _pendingJoinIdentifiers.remove(identifier);
    });
    if (error != null) {
      showHubErrorSnackBar(
        context,
        room.isSpace
            ? context.l10n.discoverJoinSpaceFailed
            : context.l10n.discoverJoinFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (room.isSpace && joinedRoomId != null) {
      _openSpace(room, joinedRoomId);
      return;
    }
    setState(() {
      _joinedIdentifiers.add(identifier);
      if (joinedRoomId != null) {
        _joinedIdentifiers.add(joinedRoomId);
      }
    });
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(context.l10n.discoverJoinedRoom)));
  }

  void _openSpace(DiscoverRoomEntry space, String roomId) {
    Navigator.of(context).pop(
      SpaceRoom(
        roomId: roomId,
        name: space.name,
        canonicalAlias: space.alias.startsWith('#') ? space.alias : null,
        avatarUrl: space.avatarUrl,
        isSpace: true,
        membership: SpaceRoomMembership.joined,
      ),
    );
  }

  String _joinIdentifier(DiscoverRoomEntry room) {
    if (room.alias.isNotEmpty) {
      return room.alias;
    }
    return room.roomId;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(
        title: Text(
          widget.spacesOnly ? l10n.discoverSpacesTitle : l10n.discoverTitle,
        ),
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            SearchBar(
              controller: _queryController,
              hintText: widget.spacesOnly
                  ? l10n.discoverSpacesHint
                  : l10n.discoverRoomsHint,
              leading: const Icon(Icons.search),
              trailing: [
                IconButton(
                  icon: Icon(Icons.close),
                  tooltip: l10n.roomSearchClear,
                  onPressed: () {
                    _queryController.clear();
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
              child: _homeserverExpanded
                  ? TextField(
                      key: const ValueKey('homeserver-field'),
                      controller: _homeserverController,
                      focusNode: _homeserverFocusNode,
                      autofocus: true,
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.dns_outlined),
                        hintText: l10n.discoverServerHint,
                        filled: true,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(28),
                          borderSide: BorderSide.none,
                        ),
                        suffixIcon: IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () {
                            _homeserverController.clear();
                            _homeserverFocusNode.unfocus();
                          },
                        ),
                      ),
                      onEditingComplete: () => _homeserverFocusNode.unfocus(),
                    )
                  : Align(
                      key: const ValueKey('homeserver-chip'),
                      alignment: Alignment.centerLeft,
                      child: FilterChip(
                        avatar: const Icon(Icons.dns_outlined),
                        label: Text(
                          _homeserverController.text.isEmpty
                              ? l10n.discoverCurrentServer
                              : _homeserverController.text,
                        ),
                        selected: _homeserverController.text.isNotEmpty,
                        showCheckmark: false,
                        onSelected: (_) =>
                            setState(() => _homeserverExpanded = true),
                        onDeleted: _homeserverController.text.isNotEmpty
                            ? _homeserverController.clear
                            : null,
                      ),
                    ),
            ),
            const SizedBox(height: 12),
            Expanded(
              child: ListenableBuilder(
                listenable: _search,
                builder: (context, _) => _buildResults(l10n),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildResults(AppLocalizations l10n) {
    final results = _search.items;
    if (results.isEmpty && _search.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    final error = _search.error;
    return Column(
      children: [
        if (_search.isLoading) const LinearProgressIndicator(),
        if (error != null) ...[
          DirectorySearchError(error: error, onRetry: _sendDiscoverRequest),
          const SizedBox(height: 8),
        ],
        Expanded(
          child: ListView.separated(
            itemCount: results.length,
            separatorBuilder: (context, index) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final item = results[index];
              final identifier = _joinIdentifier(item);
              final isJoining = _pendingJoinIdentifiers.contains(identifier);
              return ListTile(
                leading: Avatar(
                  name: item.name,
                  avatarUrl: item.avatarUrl,
                  isSpace: item.isSpace,
                ),
                title: Text(item.name),
                subtitle: Text(
                  item.isSpace
                      ? l10n.discoverSpaceSubtitle(item.alias)
                      : item.alias,
                ),
                trailing: _JoinButton(
                  isJoining: isJoining,
                  isJoined:
                      item.isJoined ||
                      _joinedIdentifiers.contains(item.roomId) ||
                      _joinedIdentifiers.contains(identifier),
                  isSpace: item.isSpace,
                  onJoin: () => _joinRoom(item),
                  onOpen: () => _openSpace(item, item.roomId),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Joins a directory entry; an already joined space can be opened instead.
class _JoinButton extends StatelessWidget {
  final bool isJoining;
  final bool isJoined;
  final bool isSpace;
  final VoidCallback onJoin;
  final VoidCallback onOpen;

  const _JoinButton({
    required this.isJoining,
    required this.isJoined,
    required this.isSpace,
    required this.onJoin,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (isJoined) {
      return isSpace
          ? OutlinedButton(onPressed: onOpen, child: Text(l10n.discoverOpen))
          : FilledButton(onPressed: null, child: Text(l10n.discoverJoined));
    }
    return FilledButton(
      onPressed: isJoining ? null : onJoin,
      child: isJoining
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(l10n.discoverJoin),
    );
  }
}
