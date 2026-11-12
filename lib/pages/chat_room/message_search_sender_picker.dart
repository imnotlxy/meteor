import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/constants/layout.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_member.dart';
import 'package:meteor/models/room_member_profile.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/services/room_member_profiles.dart';
import 'package:meteor/widgets/avatar.dart';
import 'package:meteor/widgets/loading_transition.dart';

typedef RoomMembersLoader = Future<List<RoomMember>> Function(String roomId);

/// The people a message search can be narrowed to: those of one room, or
/// those of all rooms along with whoever the user directory finds.
class MessageSearchSenders {
  /// The room the avatars are loaded for, if the people are of one room.
  final String? roomId;

  /// The people whose name or user ID contains the search text, in the
  /// order to offer them in.
  final Future<List<RoomMemberProfile>> Function(String search) load;

  /// Finds people [load] does not know: the device only has the members of
  /// a room as far as it needed them.
  final UserDirectory? directory;

  /// Names those [load] knows only by user id once they are looked up.
  final SearchSenderProfiles? profiles;

  const MessageSearchSenders({
    this.roomId,
    required this.load,
    this.directory,
    this.profiles,
  });

  /// [sender] as [profiles] has looked them up, asking for that if needed.
  /// Call while building what shows them.
  RoomMemberProfile shown(RoomMemberProfile sender) {
    final profiles = this.profiles;
    if (profiles == null) {
      return sender;
    }
    profiles.requestShown(sender.userId);
    return profiles.resolve(sender);
  }

  /// What to rebuild on for [shown] to give looked up profiles.
  Listenable get changes => profiles ?? const _NoChanges();

  /// Members who left or were banned stay pickable: their messages remain.
  factory MessageSearchSenders.ofRoom(
    String roomId,
    RoomMembersLoader loadMembers,
  ) {
    Future<List<RoomMemberProfile>>? members;
    Future<List<RoomMemberProfile>> loadOnce() async {
      final loaded = [
        for (final member in await loadMembers(roomId))
          if (member.membership != RoomMemberMembership.invited) member,
      ]..sort(_byMembershipThenName);
      return [
        for (final member in loaded)
          RoomMemberProfile(
            userId: member.userId,
            displayName: member.displayName,
            avatarUrl: member.avatarUrl,
          ),
      ];
    }

    return MessageSearchSenders(
      roomId: roomId,
      load: (search) async {
        final loading = members ??= loadOnce();
        final List<RoomMemberProfile> all;
        try {
          all = await loading;
        } on HubException {
          // The next search asks again.
          if (identical(members, loading)) {
            members = null;
          }
          rethrow;
        }
        final lowercaseSearch = search.toLowerCase();
        return [
          for (final member in all)
            if (lowercaseSearch.isEmpty ||
                member.displayName.toLowerCase().contains(lowercaseSearch) ||
                member.userId.toLowerCase().contains(lowercaseSearch))
              member,
        ];
      },
    );
  }

  factory MessageSearchSenders.ofAllRooms(SearchSenderProfiles profiles) =>
      MessageSearchSenders(
        load: (search) async {
          final senders = await Hub.messageSenders(search);
          profiles.learn(senders);
          return [for (final sender in senders) sender.profile];
        },
        profiles: profiles,
        directory: (
          search: (query, cancellation) =>
              Hub.searchDirectChatUsers(query, cancellation: cancellation),
          lookup: Hub.lookupDirectChatUser,
        ),
      );

  static int _byMembershipThenName(RoomMember a, RoomMember b) {
    final byMembership = _membershipOrder(a).compareTo(_membershipOrder(b));
    return byMembership != 0
        ? byMembership
        : a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
  }

  static int _membershipOrder(RoomMember member) =>
      member.membership == RoomMemberMembership.joined ? 0 : 1;
}

/// For people of one room, whose profiles the room's member list has.
class _NoChanges implements Listenable {
  const _NoChanges();

  @override
  void addListener(VoidCallback listener) {}

  @override
  void removeListener(VoidCallback listener) {}
}

/// The user directory search and the lookup of an entered user ID, as
/// `DirectorySearchController` runs them.
typedef UserDirectory = ({
  Future<List<DirectChatUserEntry>> Function(
    String query,
    CommandCancellation cancellation,
  )
  search,
  Future<DirectChatUserEntry?> Function(String query) lookup,
});

/// Asks whose messages to search for, in a dialog on wide windows and a
/// bottom sheet on narrow ones, as the other choices of the app are asked.
/// Completes with the selection, or with nothing when cancelled.
Future<List<RoomMemberProfile>?> showMessageSearchSenderPicker(
  BuildContext context, {
  required MessageSearchSenders senders,
  required List<RoomMemberProfile> initialSelection,
}) {
  if (MediaQuery.widthOf(context) >= kTwoPaneBreakpoint) {
    return showDialog<List<RoomMemberProfile>>(
      context: context,
      builder: (context) => MessageSearchSenderPicker(
        senders: senders,
        initialSelection: initialSelection,
      ),
    );
  }
  return showModalBottomSheet<List<RoomMemberProfile>>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (context) => MessageSearchSenderPicker(
      senders: senders,
      initialSelection: initialSelection,
      isSheet: true,
    ),
  );
}

/// Picks any number of people, searchable by name or user ID. Pops the
/// selection, or nothing when cancelled.
class MessageSearchSenderPicker extends StatefulWidget {
  final MessageSearchSenders senders;
  final List<RoomMemberProfile> initialSelection;

  /// Laid out as the content of a bottom sheet rather than as a dialog.
  final bool isSheet;

  const MessageSearchSenderPicker({
    super.key,
    required this.senders,
    required this.initialSelection,
    this.isSheet = false,
  });

  @override
  State<MessageSearchSenderPicker> createState() =>
      _MessageSearchSenderPickerState();
}

class _MessageSearchSenderPickerState extends State<MessageSearchSenderPicker> {
  static const Duration _directoryDebounceDuration = Duration(
    milliseconds: 250,
  );

  late final Map<String, RoomMemberProfile> _selected = {
    for (final sender in widget.initialSelection) sender.userId: sender,
  };
  final DirectorySearchController<DirectChatUserEntry> _directory =
      userSearchController();
  Timer? _directoryDebounce;
  String _search = '';

  /// Null until the first answer: later searches keep showing the people of
  /// the search before until theirs arrive.
  List<RoomMemberProfile>? _known;
  bool _loadFailed = false;
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _directoryDebounce?.cancel();
    _directory.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final generation = ++_loadGeneration;
    List<RoomMemberProfile>? known;
    try {
      known = await widget.senders.load(_search);
    } on HubException {
      known = null;
    }
    if (!mounted || generation != _loadGeneration) {
      return;
    }
    setState(() {
      _loadFailed = known == null;
      _known = known ?? _known;
    });
  }

  void _onSearchChanged(String value) {
    final search = value.trim();
    if (search == _search) {
      return;
    }
    _search = search;
    unawaited(_load());
    final directory = widget.senders.directory;
    if (directory == null) {
      return;
    }
    _directory.reset(isLoading: search.isNotEmpty);
    _directoryDebounce?.cancel();
    if (search.isNotEmpty) {
      _directoryDebounce = Timer(
        _directoryDebounceDuration,
        () => _directory.search(
          directory: (cancellation) => directory.search(search, cancellation),
          lookup: () => directory.lookup(search),
        ),
      );
    }
  }

  void _toggle(RoomMemberProfile sender) {
    setState(() {
      if (_selected.remove(sender.userId) == null) {
        _selected[sender.userId] = sender;
      }
    });
  }

  /// The people known on this device, then those only the directory found.
  /// Without a search, the people already picked come first, wherever they
  /// were found.
  List<RoomMemberProfile> _offered(List<RoomMemberProfile> known) {
    final offered = <String, RoomMemberProfile>{
      if (_search.isEmpty) ..._selected,
      for (final sender in known) sender.userId: sender,
    };
    for (final user in _directory.items) {
      offered.putIfAbsent(
        user.mxid,
        () => RoomMemberProfile(
          userId: user.mxid,
          displayName: user.displayName,
          avatarUrl: user.avatarUrl,
        ),
      );
    }
    return offered.values.toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final ofAllRooms = widget.senders.directory != null;

    final searchField = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16),
      child: TextField(
        autofocus: true,
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          hintText: ofAllRooms
              ? l10n.messageSearchSenderPickerSearchPeople
              : l10n.messageSearchSenderPickerSearch,
        ),
        onChanged: _onSearchChanged,
      ),
    );
    final list = ListenableBuilder(
      listenable: Listenable.merge([_directory, widget.senders.changes]),
      builder: (context, _) =>
          LoadingTransition(child: _buildList(ofAllRooms: ofAllRooms)),
    );
    final actions = [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: Text(l10n.cancel),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(_selected.values.toList()),
        child: Text(l10n.messageSearchSenderPickerApply),
      ),
    ];

    if (!widget.isSheet) {
      return AlertDialog(
        title: Text(l10n.messageSearchSenderPickerTitle),
        contentPadding: const EdgeInsets.fromLTRB(0, 16, 0, 0),
        content: SizedBox(
          width: 400,
          height: 420,
          child: Column(
            children: [
              searchField,
              const SizedBox(height: 8),
              Expanded(child: list),
            ],
          ),
        ),
        actions: actions,
      );
    }

    return FractionallySizedBox(
      heightFactor: 0.85,
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
              child: Text(
                l10n.messageSearchSenderPickerTitle,
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            searchField,
            const SizedBox(height: 8),
            Expanded(child: list),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: OverflowBar(
                alignment: MainAxisAlignment.end,
                spacing: 8,
                children: actions,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildList({required bool ofAllRooms}) {
    final known = _known;
    if (known == null && !_loadFailed) {
      return const DelayedProgressIndicator();
    }
    final offered = _offered(known ?? const []);
    if (offered.isEmpty) {
      if (_loadFailed) {
        return _SenderPickerError(onRetry: () => unawaited(_load()));
      }
      if (_directory.isLoading) {
        return const DelayedProgressIndicator();
      }
      return _NoSenders(
        message: ofAllRooms
            ? context.l10n.messageSearchSenderPickerNoPeople
            : context.l10n.messageSearchSenderPickerEmpty,
      );
    }
    return Column(
      children: [
        if (_directory.isLoading) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: ListView.builder(
            itemCount: offered.length,
            itemBuilder: (context, index) {
              final sender = widget.senders.shown(offered[index]);
              return CheckboxListTile(
                value: _selected.containsKey(sender.userId),
                onChanged: (_) => _toggle(sender),
                secondary: Avatar(
                  name: sender.displayName,
                  avatarUrl: sender.avatarUrl,
                  roomId: widget.senders.roomId,
                  radius: 16,
                ),
                title: Text(
                  sender.displayName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  sender.userId,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _NoSenders extends StatelessWidget {
  final String message;

  const _NoSenders({required this.message});

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Text(
        message,
        style: Theme.of(context).textTheme.bodyMedium
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
    );
  }
}

class _SenderPickerError extends StatelessWidget {
  final VoidCallback onRetry;

  const _SenderPickerError({required this.onRetry});

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            context.l10n.messageSearchSenderPickerFailed,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: colorScheme.error),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            icon: const Icon(Icons.refresh),
            label: Text(context.l10n.retry),
            onPressed: onRetry,
          ),
        ],
      ),
    );
  }
}
