import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/inline_error.dart';

/// Discover page for finding public rooms and spaces from Matrix room
/// directories, or joining one by its address or ID. Rooms that only let
/// people in on request can be asked to join; the request's progress shows
/// in place as sync reports it, and it can be withdrawn.
///
/// Joining a space pops the page with the joined [SpaceRoom], so the caller
/// can show it in the spaces pane; joined rooms keep the page open and offer
/// opening them, which pops the page with the room ID.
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

  @visibleForTesting
  final RoomLinkJoin joinRoom;

  @visibleForTesting
  final KnockRoom knockRoom;

  @visibleForTesting
  final OwnKnocks Function() ownKnocks;

  const DiscoverPage({
    super.key,
    this.spacesOnly = false,
    this.discoverRooms = Hub.discoverRooms,
    this.lookupRoomAddress = Hub.lookupRoomAddress,
    this.joinRoom = Hub.joinDiscoveredRoom,
    this.knockRoom = Hub.knockRoom,
    this.ownKnocks = OwnKnocks.new,
  });

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  /// The search bar's own maximum width.
  static const double _maxContentWidth = 800;

  late final TextEditingController _homeserverController;
  late final TextEditingController _queryController;
  Timer? _debounce;
  late final FocusNode _homeserverFocusNode;
  final _search = roomSearchController();
  late final OwnKnocks _ownKnocks;

  /// The inputs of the latest search; text field notifications without a
  /// change (focus, selection) must not restart it.
  (String, String)? _searchedInputs;
  final Set<String> _pendingJoinIdentifiers = <String>{};

  /// The rooms joined here, by their IDs and by the addresses they were
  /// joined by, since an entered address that could not be previewed has no
  /// room ID to match.
  final Map<String, String> _joinedRoomIds = {};
  bool _homeserverExpanded = false;

  @override
  void initState() {
    super.initState();
    _homeserverController = TextEditingController();
    _queryController = TextEditingController();
    _ownKnocks = widget.ownKnocks();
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
    _ownKnocks.dispose();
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
      joinedRoomId = await widget.joinRoom(identifier, via: room.via);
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
    if (joinedRoomId == null) {
      return;
    }
    setState(() {
      _joinedRoomIds[identifier] = joinedRoomId!;
      _joinedRoomIds[joinedRoomId] = joinedRoomId;
      _ownKnocks.joined(joinedRoomId);
    });
  }

  Future<void> _askToJoin(DiscoverRoomEntry room) async {
    final outcome = await showKnockDialog(
      context,
      room: room,
      roomIdOrAlias: _joinIdentifier(room),
      via: room.via,
      knock: widget.knockRoom,
    );
    if (!mounted || outcome == null) {
      return;
    }
    _ownKnocks.knocked(outcome);
    if (outcome.outcome == JoinSpaceRoomOutcome.joined) {
      if (room.isSpace) {
        _openSpace(room, outcome.roomId);
        return;
      }
      setState(() => _joinedRoomIds[outcome.roomId] = outcome.roomId);
    }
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

  /// Spaces open in the spaces pane and rooms in the chat; the spaces pane,
  /// which looks for spaces only, opens no rooms.
  VoidCallback? _openHandler(DiscoverRoomEntry room, String? joinedRoomId) {
    if (room.isSpace) {
      return () => _openSpace(room, joinedRoomId ?? room.roomId);
    }
    if (widget.spacesOnly || joinedRoomId == null) {
      return null;
    }
    return () => Navigator.of(context).pop(joinedRoomId);
  }

  /// The room ID of [room] if the user is in it, as far as this page knows.
  String? _joinedRoomIdOf(DiscoverRoomEntry room) {
    if (_ownKnocks.membershipOf(room) == SpaceRoomMembership.joined &&
        room.roomId.isNotEmpty) {
      return room.roomId;
    }
    return _joinedRoomIds[room.roomId] ?? _joinedRoomIds[_joinIdentifier(room)];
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
      // The search bar stops growing at its maximum width, so the chip under
      // it and the results stop with it rather than reach the window edges.
      body: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: _maxContentWidth),
          child: Padding(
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
                              tooltip: l10n.discoverClearServer,
                              icon: const Icon(Icons.close),
                              onPressed: () {
                                _homeserverController.clear();
                                _homeserverFocusNode.unfocus();
                              },
                            ),
                          ),
                          onEditingComplete: () =>
                              _homeserverFocusNode.unfocus(),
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
                    listenable: Listenable.merge([_search, _ownKnocks]),
                    builder: (context, _) => _buildResults(l10n),
                  ),
                ),
              ],
            ),
          ),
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
        if (results.isEmpty && error == null && !_search.isLoading)
          Expanded(
            child: _EmptyDirectory(
              query: _searchedInputs?.$2 ?? '',
              spacesOnly: widget.spacesOnly,
              isOtherServer: _normalizedHomeserver().isNotEmpty,
              onBrowseOtherServer: () =>
                  setState(() => _homeserverExpanded = true),
            ),
          )
        else
          Expanded(
            child: ListView.separated(
              itemCount: results.length,
              separatorBuilder: (context, index) => const Divider(height: 1),
              itemBuilder: (context, index) {
                final item = results[index];
                final identifier = _joinIdentifier(item);
                final isJoining = _pendingJoinIdentifiers.contains(identifier);
                final joinedRoomId = _joinedRoomIdOf(item);
                final isJoined =
                    joinedRoomId != null ||
                    _ownKnocks.membershipOf(item) == SpaceRoomMembership.joined;
                final knockStatus = isJoined
                    ? OwnKnockStatus.none
                    : _ownKnocks.statusOf(item);
                final statusLabel = ownKnockStatusLabel(l10n, knockStatus);
                final withdrawFailure = _ownKnocks.withdrawFailureOf(item);
                return ListTile(
                  leading: Avatar(
                    name: item.name,
                    avatarUrl: item.avatarUrl,
                    isSpace: item.isSpace,
                  ),
                  title: Text(item.name),
                  subtitle: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        item.isSpace
                            ? l10n.discoverSpaceSubtitle(item.alias)
                            : item.alias,
                      ),
                      if (statusLabel != null) Text(statusLabel),
                      if (withdrawFailure != null)
                        InlineError(
                          hubErrorMessage(
                            l10n,
                            l10n.knockWithdrawFailed,
                            withdrawFailure,
                          ),
                        ),
                    ],
                  ),
                  trailing: _JoinButton(
                    isJoining: isJoining || _ownKnocks.isBusy(item),
                    isJoined: isJoined,
                    isSpace: item.isSpace,
                    asksToJoin: item.asksToJoin,
                    knockStatus: knockStatus,
                    onJoin: () => _joinRoom(item),
                    onAskToJoin: () => unawaited(_askToJoin(item)),
                    onWithdraw: () => unawaited(_ownKnocks.withdraw(item)),
                    onOpen: _openHandler(item, joinedRoomId),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }
}

/// Joins a directory entry, or asks to join one that only lets people in on
/// request; a pending request can be withdrawn, and an already joined room
/// or space can be opened instead.
class _JoinButton extends StatelessWidget {
  final bool isJoining;
  final bool isJoined;
  final bool isSpace;
  final bool asksToJoin;
  final OwnKnockStatus knockStatus;
  final VoidCallback onJoin;
  final VoidCallback onAskToJoin;
  final VoidCallback onWithdraw;

  /// Null for a joined room whose ID is unknown, which then cannot be
  /// opened from here.
  final VoidCallback? onOpen;

  const _JoinButton({
    required this.isJoining,
    required this.isJoined,
    required this.isSpace,
    required this.asksToJoin,
    required this.knockStatus,
    required this.onJoin,
    required this.onAskToJoin,
    required this.onWithdraw,
    required this.onOpen,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    if (isJoined) {
      return OutlinedButton(onPressed: onOpen, child: Text(l10n.discoverOpen));
    }
    const spinner = SizedBox.square(
      dimension: 18,
      child: CircularProgressIndicator(strokeWidth: 2),
    );
    return switch (knockStatus) {
      OwnKnockStatus.pending => OutlinedButton(
        onPressed: isJoining ? null : onWithdraw,
        child: isJoining ? spinner : Text(l10n.knockWithdraw),
      ),
      OwnKnockStatus.banned => FilledButton(
        onPressed: null,
        child: Text(l10n.discoverJoin),
      ),
      OwnKnockStatus.declined => FilledButton(
        onPressed: isJoining ? null : onAskToJoin,
        child: Text(l10n.knockAskAgain),
      ),
      OwnKnockStatus.none when asksToJoin => FilledButton(
        onPressed: isJoining ? null : onAskToJoin,
        child: Text(l10n.spaceRoomAskToJoin),
      ),
      OwnKnockStatus.none ||
      OwnKnockStatus.accepted ||
      OwnKnockStatus.invited => FilledButton(
        onPressed: isJoining ? null : onJoin,
        child: isJoining ? spinner : Text(l10n.discoverJoin),
      ),
    };
  }
}

/// Fills the results area while there are none, so the page never sits
/// blank: an empty directory explains what else to try, and a search that
/// matched nothing says so.
class _EmptyDirectory extends StatelessWidget {
  final String query;
  final bool spacesOnly;
  final bool isOtherServer;
  final VoidCallback onBrowseOtherServer;

  const _EmptyDirectory({
    required this.query,
    required this.spacesOnly,
    required this.isOtherServer,
    required this.onBrowseOtherServer,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final textTheme = Theme.of(context).textTheme;
    final title = query.isEmpty
        ? spacesOnly
              ? l10n.discoverEmptySpaceDirectory
              : l10n.discoverEmptyDirectory
        : spacesOnly
        ? l10n.discoverNoSpaceMatches(query)
        : l10n.discoverNoMatches(query);

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 32),
      child: Column(
        children: [
          Icon(
            Icons.travel_explore,
            size: 48,
            color: colorScheme.onSurfaceVariant,
          ),
          const SizedBox(height: 16),
          Text(
            title,
            textAlign: TextAlign.center,
            style: textTheme.titleMedium,
          ),
          const SizedBox(height: 8),
          Text(
            l10n.discoverEmptyHint,
            textAlign: TextAlign.center,
            style: textTheme.bodyMedium?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
          if (!isOtherServer) ...[
            const SizedBox(height: 16),
            OutlinedButton.icon(
              onPressed: onBrowseOtherServer,
              icon: const Icon(Icons.dns_outlined),
              label: Text(l10n.discoverBrowseOtherServer),
            ),
          ],
        ],
      ),
    );
  }
}
