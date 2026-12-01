// The calls section beside the chats and the spaces: the calls going on in
// the account's rooms on top, and below them the call log, newest first,
// with the calls in a row that only repeat each other folded into one row.
import 'dart:async';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/call_log.dart';
import 'package:meteor/models/call_session.dart';
import 'package:meteor/models/chat_call.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/models/room_summary.dart';
import 'package:meteor/pages/call/call_button.dart';
import 'package:meteor/pages/call/call_scope.dart';
import 'package:meteor/pages/call/call_widgets.dart';
import 'package:meteor/pages/chat_room/message_time.dart';
import 'package:meteor/pages/room_list/room_search_bar.dart';
import 'package:meteor/pages/room_list/rooms_by_id.dart';
import 'package:meteor/pages/spaces/spaces_pane_header.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/fab_clearance.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/widgets/pop_dialog_menu.dart';
import 'package:meteor/widgets/status_view.dart';

import 'call_log_groups.dart';

import 'package:meteor/services/account_scope.dart';

/// What the calls section reads of the account, so that it can be tested
/// without Rust.
abstract interface class CallLogSource {
  Future<CallLogPage> page({
    CallLogEntry? before,
    int limit,
    bool missedOnly,
    String? query,
  });

  Future<List<CallSession>> ongoing();

  Future<void> hide(String roomId, String eventId);

  /// The log reads differently, or a call may have started or ended.
  Stream<void> get changes;

  /// Changes of the calls of every room.
  Stream<CallSession> get sessions;

  Future<RoomMemberProfile?> member(String roomId, String userId);
}

/// The source of an account.
class HubCallLogSource implements CallLogSource {
  const HubCallLogSource(this._hub);

  final AccountHub _hub;

  @override
  Future<CallLogPage> page({
    CallLogEntry? before,
    int limit = CallsPane.pageSize,
    bool missedOnly = false,
    String? query,
  }) => _hub.callLog(
    before: before?.position,
    limit: limit,
    missedOnly: missedOnly,
    query: query,
  );

  @override
  Future<List<CallSession>> ongoing() => _hub.ongoingCalls();

  @override
  Future<void> hide(String roomId, String eventId) =>
      _hub.hideCallLogEntry(roomId, eventId);

  @override
  Stream<void> get changes => _hub.events.callLogChanged;

  @override
  Stream<CallSession> get sessions => _hub.events.callSession;

  @override
  Future<RoomMemberProfile?> member(String roomId, String userId) async {
    final found = await _hub.roomMemberProfiles(roomId, [userId]);
    return found.profiles.where((p) => p.userId == userId).firstOrNull;
  }
}

/// Whether the room's call goes on, for the user or anyone else.
bool isCallOngoing(CallSession session) =>
    session.participants.isNotEmpty ||
    session.own.state == OwnCallState.joining ||
    session.own.state == OwnCallState.joined;

bool _isOwnCall(CallSession session) =>
    session.own.state == OwnCallState.joining ||
    session.own.state == OwnCallState.joined;

class CallsPane extends StatefulWidget {
  static const pageSize = 50;

  /// That of the account when null.
  final CallLogSource? source;

  /// The rooms the calls were in, which each call's row follows for its
  /// room's name, picture and kind.
  final RoomsById rooms;
  final bool isTwoPane;

  /// Calls are started from a button beside the search, as beside a
  /// navigation rail, rather than from a floating one.
  final bool startsFromHeader;
  final ValueChanged<CallLogEntry> onOpenCall;
  final ValueChanged<String> onOpenRoom;
  final VoidCallback onStartCall;
  final VoidCallback onOpenSettings;

  /// Starts or joins the room's call; by default as the room's call button
  /// does.
  final Future<void> Function(BuildContext context, String roomId, bool video)
  call;

  const CallsPane({
    super.key,
    this.source,
    required this.rooms,
    required this.isTwoPane,
    required this.startsFromHeader,
    required this.onOpenCall,
    required this.onOpenRoom,
    required this.onStartCall,
    required this.onOpenSettings,
    this.call = _enterCall,
  });

  static Future<void> _enterCall(
    BuildContext context,
    String roomId,
    bool video,
  ) => enterCall(context, roomId, video: video);

  @override
  State<CallsPane> createState() => _CallsPaneState();
}

class _CallsPaneState extends State<CallsPane> with AccountScoped {
  late final CallLogSource _source = widget.source ?? HubCallLogSource(hub);
  final _search = TextEditingController();
  final _scroll = ScrollController();
  late final StreamSubscription<void> _changes;
  late final StreamSubscription<CallSession> _sessions;
  Timer? _searchDebounce;

  List<CallLogEntry>? _entries;
  var _hasMore = false;
  var _failed = false;
  var _missedOnly = false;
  var _query = '';

  /// Answers of earlier reads are dropped: the filter or the log changed
  /// since.
  var _generation = 0;
  var _isLoadingMore = false;
  final _ongoing = <String, CallSession>{};
  final _profiles = <(String, String), RoomMemberProfile?>{};

  @override
  void initState() {
    super.initState();
    _search.addListener(_onQueryChanged);
    _scroll.addListener(_onScroll);
    _changes = _source.changes.listen((_) => _reload());
    _sessions = _source.sessions.listen(_onSession);
    unawaited(_reload());
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    unawaited(_changes.cancel());
    unawaited(_sessions.cancel());
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    final query = _search.text.trim();
    if (query == _query) return;
    _query = query;
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), _restart);
  }

  void _setMissedOnly(bool missedOnly) {
    if (missedOnly == _missedOnly) return;
    setState(() => _missedOnly = missedOnly);
    _restart();
  }

  /// A new filter starts over from the newest call.
  void _restart() {
    setState(() => _entries = null);
    unawaited(_reload());
  }

  /// Reads as much of the log again as is shown, so that the list keeps
  /// its place.
  Future<void> _reload() async {
    final generation = ++_generation;
    unawaited(_loadOngoing());
    try {
      final page = await _source.page(
        limit: math.max(CallsPane.pageSize, _entries?.length ?? 0),
        missedOnly: _missedOnly,
        query: _query.isEmpty ? null : _query,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _entries = page.entries;
        _hasMore = page.hasMore;
        _failed = false;
      });
    } on HubException catch (error) {
      if (!mounted || generation != _generation || error.isSessionEnd) return;
      setState(() => _failed = _entries == null);
    }
  }

  Future<void> _loadMore() async {
    final entries = _entries;
    if (_isLoadingMore || !_hasMore || entries == null || entries.isEmpty) {
      return;
    }
    _isLoadingMore = true;
    final generation = _generation;
    try {
      final page = await _source.page(
        before: entries.last,
        missedOnly: _missedOnly,
        query: _query.isEmpty ? null : _query,
      );
      if (!mounted || generation != _generation) return;
      setState(() {
        _entries = [...entries, ...page.entries];
        _hasMore = page.hasMore;
      });
    } on HubException {
      // Scrolling to the end again asks once more.
    } finally {
      _isLoadingMore = false;
    }
  }

  void _onScroll() {
    final position = _scroll.position;
    if (position.extentAfter < 600) unawaited(_loadMore());
  }

  Future<void> _loadOngoing() async {
    final List<CallSession> sessions;
    try {
      sessions = await _source.ongoing();
    } on HubException {
      return;
    }
    if (!mounted) return;
    setState(() {
      _ongoing
        ..clear()
        ..addEntries(
          sessions.map((session) => MapEntry(session.roomId, session)),
        );
    });
  }

  void _onSession(CallSession session) {
    if (!mounted) return;
    final isKnown = _ongoing.containsKey(session.roomId);
    final goesOn = isCallOngoing(session);
    if (!isKnown && !goesOn) return;
    setState(() {
      if (goesOn) {
        _ongoing[session.roomId] = session;
      } else {
        _ongoing.remove(session.roomId);
      }
    });
  }

  RoomMemberProfile? _profileOf(String roomId, String userId) {
    final key = (roomId, userId);
    if (_profiles.containsKey(key)) return _profiles[key];
    _profiles[key] = null;
    unawaited(() async {
      try {
        final profile = await _source.member(roomId, userId);
        if (mounted && profile != null) {
          setState(() => _profiles[key] = profile);
        }
      } on HubException {
        // The user id stands in for the name.
      }
    }());
    return null;
  }

  Future<void> _hide(CallLogGroup group) async {
    final hidden = group.entries.toSet();
    setState(() {
      _entries = [
        for (final entry in _entries ?? const <CallLogEntry>[])
          if (!hidden.contains(entry)) entry,
      ];
    });
    try {
      for (final entry in group.entries) {
        await _source.hide(entry.roomId, entry.eventId);
      }
    } on HubException {
      // The log as stored shows again what could not be hidden.
      await _reload();
    }
  }

  Future<void> _showMenu(CallLogGroup group, Offset position) async {
    final l10n = context.l10n;
    final entry = group.newest;
    final chosen = await showPopDialogMenu<_RowAction>(
      context: context,
      position: RelativeRect.fromLTRB(
        position.dx,
        position.dy,
        position.dx,
        position.dy,
      ),
      items: [
        PopDialogMenuItem(
          value: _RowAction.callVoice,
          icon: Icons.call_outlined,
          label: l10n.callsCallBackVoice,
        ),
        PopDialogMenuItem(
          value: _RowAction.callVideo,
          icon: Icons.videocam_outlined,
          label: l10n.callsCallBackVideo,
        ),
        PopDialogMenuItem(
          value: _RowAction.openRoom,
          icon: Icons.chat_bubble_outline,
          label: l10n.callsOpenRoom,
        ),
        const PopupMenuDivider(),
        PopDialogMenuItem(
          value: _RowAction.remove,
          icon: Icons.delete_outline,
          label: l10n.callsRemove,
          destructive: true,
        ),
      ],
    );
    if (!mounted || chosen == null) return;
    switch (chosen) {
      case _RowAction.callVoice:
        await widget.call(context, entry.roomId, false);
      case _RowAction.callVideo:
        await widget.call(context, entry.roomId, true);
      case _RowAction.openRoom:
        widget.onOpenRoom(entry.roomId);
      case _RowAction.remove:
        await _hide(group);
    }
  }

  void _returnToCall() => CallScope.maybeOf(context)?.showCallScreen();

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final startButton = widget.startsFromHeader
        ? _StartCallButton(onPressed: widget.onStartCall)
        : null;

    return Stack(
      children: [
        Column(
          children: [
            if (widget.isTwoPane) const SizedBox(height: 8),
            SpacesPaneHeader(
              title: l10n.roomListCalls,
              actions: [
                IconButton(
                  tooltip: l10n.settingsTitle,
                  icon: const Icon(Icons.settings),
                  onPressed: widget.onOpenSettings,
                ),
              ],
            ),
            RoomSearchBar(
              controller: _search,
              hintText: l10n.callsSearchHint,
              action: startButton,
            ),
            _FilterBar(missedOnly: _missedOnly, onChanged: _setMissedOnly),
            Expanded(child: LoadingTransition(child: _buildBody(context))),
          ],
        ),
        if (startButton == null)
          PositionedDirectional(
            end: kFloatingActionButtonMargin,
            bottom: floatingFabBottomOffset(context),
            child: FloatingActionButton.extended(
              heroTag: null,
              onPressed: widget.onStartCall,
              icon: const Icon(Icons.add_call),
              label: Text(l10n.callsStartCall),
            ),
          ),
      ],
    );
  }

  Widget _buildBody(BuildContext context) {
    final l10n = context.l10n;
    final entries = _entries;
    if (entries == null) {
      if (_failed) {
        return StatusView.error(
          message: l10n.callsLoadFailed,
          onRetry: () => unawaited(_reload()),
        );
      }
      return const DelayedProgressIndicator();
    }
    final ongoing = _ongoing.values.toList()
      ..sort((a, b) {
        final own = (_isOwnCall(b) ? 1 : 0) - (_isOwnCall(a) ? 1 : 0);
        if (own != 0) return own;
        return a.roomId.compareTo(b.roomId);
      });
    final isFiltered = _missedOnly || _query.isNotEmpty;
    final shownOngoing = isFiltered ? const <CallSession>[] : ongoing;
    if (entries.isEmpty && shownOngoing.isEmpty) {
      if (_query.isNotEmpty) {
        return StatusView(icon: Icons.search_off, title: l10n.callsNoMatches);
      }
      if (_missedOnly) {
        return StatusView(icon: Icons.call_missed, title: l10n.callsNoMissed);
      }
      return StatusView(
        icon: Icons.call_outlined,
        title: l10n.callsEmptyTitle,
        message: l10n.callsEmptyBody,
        action: FilledButton.tonalIcon(
          onPressed: widget.onStartCall,
          icon: const Icon(Icons.add_call),
          label: Text(l10n.callsStartCall),
        ),
      );
    }

    final now = DateTime.now();
    final rows = <Widget>[
      if (shownOngoing.isNotEmpty) ...[
        _SectionLabel(l10n.callsOngoing),
        for (final session in shownOngoing)
          RoomOf(
            key: ValueKey(('ongoing', session.roomId)),
            rooms: widget.rooms,
            roomId: session.roomId,
            builder: (context, room) => _OngoingCallRow(
              session: session,
              room: room,
              profileOf: (userId) => _profileOf(session.roomId, userId),
              onTap: () => widget.onOpenRoom(session.roomId),
              onJoin: _isOwnCall(session)
                  ? _returnToCall
                  : () =>
                        unawaited(widget.call(context, session.roomId, false)),
            ),
          ),
      ],
      for (final day in groupCallLog(entries)) ...[
        _SectionLabel(formatDaySeparatorLabel(day.day, now, l10n)),
        for (final group in day.groups)
          RoomOf(
            key: ValueKey((group.newest.roomId, group.newest.eventId)),
            rooms: widget.rooms,
            roomId: group.newest.roomId,
            builder: (context, room) => _CallLogRow(
              group: group,
              room: room,
              onTap: () => widget.onOpenCall(group.newest),
              onCallBack: () => unawaited(
                widget.call(
                  context,
                  group.newest.roomId,
                  group.newest.call.isVideo,
                ),
              ),
              onMenu: (position) => unawaited(_showMenu(group, position)),
            ),
          ),
      ],
      if (_hasMore)
        const Padding(
          padding: EdgeInsets.all(16),
          child: Center(child: CircularProgressIndicator()),
        ),
    ];
    return ListView(
      controller: _scroll,
      padding: widget.startsFromHeader
          ? null
          : EdgeInsets.only(bottom: extendedFabClearance(context)),
      children: rows,
    );
  }
}

enum _RowAction { callVoice, callVideo, openRoom, remove }

/// Starts a call, the way the button beside the room search starts a chat.
class _StartCallButton extends StatelessWidget {
  final VoidCallback onPressed;

  const _StartCallButton({required this.onPressed});

  @override
  Widget build(BuildContext context) {
    return IconButton.filledTonal(
      tooltip: context.l10n.callsStartCall,
      style: IconButton.styleFrom(
        fixedSize: const Size.square(RoomSearchBar.height),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
      ),
      onPressed: onPressed,
      icon: const Icon(Icons.add_call),
    );
  }
}

class _FilterBar extends StatelessWidget {
  final bool missedOnly;
  final ValueChanged<bool> onChanged;

  const _FilterBar({required this.missedOnly, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    // As in the room list, unselected chips are drawn as outlines only on
    // the tinted pane.
    return Theme(
      data: theme.copyWith(canvasColor: Colors.transparent),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Row(
          spacing: 8,
          children: [
            ChoiceChip(
              key: const ValueKey('callsFilterAll'),
              label: Text(l10n.callsFilterAll),
              selected: !missedOnly,
              onSelected: (_) => onChanged(false),
            ),
            ChoiceChip(
              key: const ValueKey('callsFilterMissed'),
              label: Text(l10n.callsFilterMissed),
              selected: missedOnly,
              onSelected: (_) => onChanged(true),
            ),
          ],
        ),
      ),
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
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 4),
      child: Text(
        text,
        style: theme.textTheme.titleSmall?.copyWith(
          color: theme.colorScheme.primary,
        ),
      ),
    );
  }
}

/// The room's avatar, which in a direct chat is the other person's.
class _RoomAvatar extends StatelessWidget {
  final String roomId;
  final RoomSummary? room;

  const _RoomAvatar({required this.roomId, required this.room});

  @override
  Widget build(BuildContext context) {
    final room = this.room;
    return Avatar(
      name: room?.name ?? roomId,
      avatarUrl: room?.avatarUrl,
      roomId: roomId,
      presenceUserId: room?.directUserId,
    );
  }
}

class _OngoingCallRow extends StatelessWidget {
  final CallSession session;
  final RoomSummary? room;
  final RoomMemberProfile? Function(String userId) profileOf;
  final VoidCallback onTap;
  final VoidCallback onJoin;

  const _OngoingCallRow({
    required this.session,
    required this.room,
    required this.profileOf,
    required this.onTap,
    required this.onJoin,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final colorScheme = Theme.of(context).colorScheme;
    final people = <String>{
      for (final participant in session.participants) participant.userId,
    }.toList();
    final isVideo = session.participants.any(
      (participant) => participant.intent == CallIntent.video,
    );
    final isOwn = _isOwnCall(session);

    return ListTile(
      contentPadding: const EdgeInsetsDirectional.only(start: 16, end: 12),
      leading: _RoomAvatar(roomId: session.roomId, room: room),
      title: Text(
        room?.name ?? session.roomId,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Row(
        children: [
          Flexible(
            child: Text(
              l10n.callsOngoingKind(isVideo ? 'video' : 'voice', people.length),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: colorScheme.primary),
            ),
          ),
          const SizedBox(width: 8),
          _FirstAvatars(userIds: people, profileOf: profileOf),
        ],
      ),
      trailing: FilledButton.icon(
        onPressed: onJoin,
        icon: Icon(isOwn ? Icons.phone_in_talk : Icons.call),
        label: Text(isOwn ? l10n.callReturn : l10n.callsJoin),
      ),
      onTap: onTap,
    );
  }
}

/// The first few people in a call, overlapping.
class _FirstAvatars extends StatelessWidget {
  static const _shown = 3;
  static const _radius = 10.0;

  final List<String> userIds;
  final RoomMemberProfile? Function(String userId) profileOf;

  const _FirstAvatars({required this.userIds, required this.profileOf});

  @override
  Widget build(BuildContext context) {
    final shown = userIds.take(_shown).toList();
    if (shown.isEmpty) return const SizedBox.shrink();
    final colorScheme = Theme.of(context).colorScheme;
    const step = _radius * 1.4;
    return SizedBox(
      width: _radius * 2 + step * (shown.length - 1) + 2,
      height: _radius * 2 + 2,
      child: Stack(
        children: [
          for (final (index, userId) in shown.indexed)
            PositionedDirectional(
              start: step * index,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: colorScheme.surface),
                ),
                child: Avatar(
                  name: profileOf(userId)?.displayName ?? userId,
                  avatarUrl: profileOf(userId)?.avatarUrl,
                  radius: _radius,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CallLogRow extends StatelessWidget {
  final CallLogGroup group;
  final RoomSummary? room;
  final VoidCallback onTap;
  final VoidCallback onCallBack;
  final ValueChanged<Offset> onMenu;

  const _CallLogRow({
    required this.group,
    required this.room,
    required this.onTap,
    required this.onCallBack,
    required this.onMenu,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final entry = group.newest;
    final call = entry.call;
    final outcome = _shownOutcome(call);
    final isMissed = outcome == ChatCallOutcome.missed;
    final accent = isMissed ? colorScheme.error : colorScheme.onSurfaceVariant;
    final name = room?.name ?? entry.roomId;
    final duration = call.duration;
    final isGroup = room != null && !room!.isDirect;
    final details = [
      _outcomeText(l10n, call, outcome),
      if (isGroup && call.participants.isNotEmpty)
        l10n.callsPeople(call.participants.length),
      formatMessageTime(call.startedAt),
      if (duration != null && outcome == ChatCallOutcome.ended)
        formatCallDuration(duration),
    ].join(' · ');

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: (details) => onMenu(details.globalPosition),
      onLongPressStart: (details) => onMenu(details.globalPosition),
      child: ListTile(
        contentPadding: const EdgeInsetsDirectional.only(start: 16, end: 8),
        leading: _RoomAvatar(roomId: entry.roomId, room: room),
        title: Text.rich(
          TextSpan(
            text: name,
            children: [
              if (group.count > 1)
                TextSpan(text: ' ${l10n.callsMergedCount(group.count)}'),
            ],
          ),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: isMissed ? TextStyle(color: colorScheme.error) : null,
        ),
        subtitle: Row(
          children: [
            Icon(_outcomeIcon(call, outcome), size: 16, color: accent),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                details,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: accent),
              ),
            ),
          ],
        ),
        trailing: IconButton(
          tooltip: l10n.callsCallBack,
          icon: Icon(
            call.isVideo ? Icons.videocam_outlined : Icons.call_outlined,
          ),
          onPressed: onCallBack,
        ),
        onTap: onTap,
      ),
    );
  }

  /// A call still going on is not missed or unanswered yet, however it
  /// stands so far.
  static ChatCallOutcome _shownOutcome(ChatCall call) => switch (call.outcome) {
    ChatCallOutcome.missed ||
    ChatCallOutcome.noAnswer when call.isOpen => ChatCallOutcome.ended,
    final outcome => outcome,
  };

  static bool _wasIn(ChatCall call) =>
      call.participants.any((participant) => participant.isMe);

  static String _outcomeText(
    AppLocalizations l10n,
    ChatCall call,
    ChatCallOutcome outcome,
  ) {
    if (outcome != ChatCallOutcome.ended || !_wasIn(call)) {
      return call.describe(l10n, isOngoing: call.isOpen);
    }
    return call.isOutgoing
        ? l10n.callsOutgoing(call.kind)
        : l10n.callsIncoming(call.kind);
  }

  static IconData _outcomeIcon(ChatCall call, ChatCallOutcome outcome) =>
      switch (outcome) {
        ChatCallOutcome.ended when !_wasIn(call) => Icons.call_outlined,
        ChatCallOutcome.ended =>
          call.isOutgoing ? Icons.call_made : Icons.call_received,
        ChatCallOutcome.missed => Icons.call_missed,
        ChatCallOutcome.declined => Icons.call_end,
        ChatCallOutcome.declinedByOthers ||
        ChatCallOutcome.noAnswer => Icons.call_missed_outgoing,
      };
}
