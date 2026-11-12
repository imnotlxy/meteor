import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/pages/new_chat/own_knocks.dart';
import 'package:meteor/pages/room_link_sheet.dart';
import 'package:meteor/pages/room_preview_details.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/theme/motion.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/search_clear_button.dart';
import 'package:meteor/widgets/status_view.dart';

/// Discover page for finding public rooms and spaces from Matrix room
/// directories, or one by its address or ID. A room opens in a preview first,
/// where it is joined, or asked to join when it only lets people in on
/// request; the request's progress shows in place as sync reports it, and it
/// can be withdrawn.
///
/// Joining a space pops the page with the joined [SpaceRoom], so the caller
/// can show it in the spaces pane, and joining a room pops it with the room
/// ID, so the caller can open the room. Rooms joined before offer opening
/// them.
class DiscoverPage extends StatefulWidget {
  /// Lists only spaces, for joining a space from the spaces pane.
  final bool spacesOnly;

  @visibleForTesting
  final Future<List<DiscoverRoomEntry>> Function({
    required String homeserver,
    required String query,
    required bool spacesOnly,
    CommandCancellation? cancellation,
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

  @visibleForTesting
  final RoomPreviewLoad? previewRoom;

  DiscoverPage({
    super.key,
    this.spacesOnly = false,
    Future<List<DiscoverRoomEntry>> Function({
      required String homeserver,
      required String query,
      required bool spacesOnly,
      CommandCancellation? cancellation,
    })?
    discoverRooms,
    Future<DiscoverRoomEntry?> Function(String query)? lookupRoomAddress,
    RoomLinkJoin? joinRoom,
    KnockRoom? knockRoom,
    this.ownKnocks = OwnKnocks.new,
    this.previewRoom,
  }) : discoverRooms = discoverRooms ?? Hub.discoverRooms,
       lookupRoomAddress = lookupRoomAddress ?? Hub.lookupRoomAddress,
       joinRoom = joinRoom ?? Hub.joinDiscoveredRoom,
       knockRoom = knockRoom ?? Hub.knockRoom;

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
      directory: (cancellation) => widget.discoverRooms(
        homeserver: homeserver,
        query: query,
        spacesOnly: widget.spacesOnly,
        cancellation: cancellation,
      ),
      lookup: () => widget.lookupRoomAddress(query),
    );
  }

  Future<void> _preview(DiscoverRoomEntry room) async {
    final joined = await showRoomPreviewSheet(
      context,
      room,
      ownKnocks: _ownKnocks,
      join: widget.joinRoom,
      knock: widget.knockRoom,
      previewRoom: widget.previewRoom,
    );
    if (!mounted || joined == null) {
      return;
    }
    _ownKnocks.joined(joined.roomId);
    if (joined.isSpace) {
      _openSpace(room, joined.roomId);
    } else if (!widget.spacesOnly) {
      Navigator.of(context).pop(joined.roomId);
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
  VoidCallback? _openHandler(DiscoverRoomEntry room) {
    if (room.isSpace) {
      return () => _openSpace(room, room.roomId);
    }
    if (widget.spacesOnly) {
      return null;
    }
    return () => Navigator.of(context).pop(room.roomId);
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
                    SearchClearButton(
                      controller: _queryController,
                      tooltip: l10n.roomSearchClear,
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                AnimatedSwitcher(
                  duration: Motion.of(context).short3,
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
                    builder: (context, _) =>
                        LoadingTransition(child: _buildResults(l10n)),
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
    if (results.isEmpty && _search.isLoading && _search.error == null) {
      return const DelayedProgressIndicator();
    }
    final error = _search.error;
    return Column(
      children: [
        if (_search.isLoading) const LinearProgressIndicator(),
        if (error != null) ...[
          DirectorySearchError(
            error: error,
            onRetry: () => _search.retry(_sendDiscoverRequest),
          ),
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
                final isJoined =
                    item.roomId.isNotEmpty &&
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
                  onTap: isJoined
                      ? _openHandler(item)
                      : () => unawaited(_preview(item)),
                  trailing: switch (knockStatus) {
                    _ when isJoined => OutlinedButton(
                      onPressed: _openHandler(item),
                      child: Text(l10n.discoverOpen),
                    ),
                    OwnKnockStatus.pending => _WithdrawButton(
                      isBusy: _ownKnocks.isBusy(item),
                      onWithdraw: () => unawaited(_ownKnocks.withdraw(item)),
                    ),
                    _ => null,
                  },
                );
              },
            ),
          ),
      ],
    );
  }
}

/// Withdraws a pending request to join right from the list, without opening
/// the room's preview again.
class _WithdrawButton extends StatelessWidget {
  final bool isBusy;
  final VoidCallback onWithdraw;

  const _WithdrawButton({required this.isBusy, required this.onWithdraw});

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: isBusy ? null : onWithdraw,
      child: isBusy
          ? const SizedBox.square(
              dimension: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : Text(context.l10n.knockWithdraw),
    );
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
    final title = query.isEmpty
        ? spacesOnly
              ? l10n.discoverEmptySpaceDirectory
              : l10n.discoverEmptyDirectory
        : spacesOnly
        ? l10n.discoverNoSpaceMatches(query)
        : l10n.discoverNoMatches(query);

    return StatusView(
      icon: Icons.travel_explore,
      title: title,
      message: l10n.discoverEmptyHint,
      action: isOtherServer
          ? null
          : OutlinedButton.icon(
              onPressed: onBrowseOtherServer,
              icon: const Icon(Icons.dns_outlined),
              label: Text(l10n.discoverBrowseOtherServer),
            ),
    );
  }
}
