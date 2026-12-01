import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/l10n/hub_errors.dart';
import 'package:meteor/models/account_profile.dart';
import 'package:meteor/models/created_room.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/room_security.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/models/trimmed_text.dart';
import 'package:meteor/services/directory_search.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/content_width.dart';
import 'package:meteor/widgets/directory_search_error.dart';
import 'package:meteor/widgets/error_snack_bar.dart';
import 'package:meteor/widgets/inline_error.dart';
import 'package:meteor/widgets/loading_transition.dart';
import 'package:meteor/services/account_scope.dart';

/// Form for creating non-DM Matrix rooms with optional initial invitees.
class NewRoomPage extends StatefulWidget {
  /// The space the new room is created in, if any.
  final SpaceRoom? parentSpace;

  const NewRoomPage({super.key, this.parentSpace});

  @override
  State<NewRoomPage> createState() => _NewRoomPageState();
}

class _NewRoomPageState extends State<NewRoomPage> with AccountScoped {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _aliasController = TextEditingController();
  final TextEditingController _topicController = TextEditingController();
  final TextEditingController _inviteSearchController = TextEditingController();
  Timer? _searchDebounce;
  final _search = userSearchController();
  final List<DirectChatUserEntry> _invitees = [];
  RoomJoinRule _joinRule = RoomJoinRule.invite;
  bool _publishInDirectory = false;
  bool _isEncrypted = true;
  bool _isCreating = false;
  final _nameFocusNode = FocusNode();

  /// Set by a submission without a name, until the name is typed.
  bool _isNameMissing = false;
  final _aliasFocusNode = FocusNode();

  /// Set by a submission whose address is taken, until the address changes.
  bool _isAliasTaken = false;
  HubException? _createError;
  late String? _serverName = account.accountInfo.profile?.serverName;

  @override
  void initState() {
    super.initState();
    if (_serverName == null) {
      unawaited(_loadServerName());
    }
  }

  Future<void> _loadServerName() async {
    final profile = await account.accountInfo.loadCached();
    if (mounted && profile != null) {
      setState(() => _serverName = profile.serverName);
    }
  }

  /// Brings the address field and its error into view: the focus may
  /// already be on it, left there when the user scrolled on to the button
  /// on a screen too small for the whole form, and then nothing moves.
  void _revealAliasField() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final field = _aliasFocusNode.context;
      if (field != null && field.mounted) {
        unawaited(Scrollable.ensureVisible(field, alignment: 0.5));
      }
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _search.dispose();
    _nameController.dispose();
    _nameFocusNode.dispose();
    _aliasFocusNode.dispose();
    _aliasController.dispose();
    _topicController.dispose();
    _inviteSearchController.dispose();
    super.dispose();
  }

  void _onInviteSearchChanged(String value) {
    _search.reset(isLoading: value.trim().isNotEmpty);
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      _sendInviteSearchRequest,
    );
  }

  void _sendInviteSearchRequest() {
    final query = _inviteSearchController.text.trim();
    if (query.isEmpty) {
      _search.reset();
      return;
    }
    _search.search(
      directory: (cancellation) =>
          hub.searchDirectChatUsers(query, cancellation: cancellation),
      lookup: () => hub.lookupDirectChatUser(query),
    );
  }

  void _addInvitee(DirectChatUserEntry user) {
    if (_invitees.any((invitee) => invitee.mxid == user.mxid)) {
      return;
    }

    _searchDebounce?.cancel();
    _search.reset();
    setState(() {
      _invitees.add(user);
      _inviteSearchController.clear();
    });
  }

  void _removeInvitee(String mxid) {
    setState(() {
      _invitees.removeWhere((invitee) => invitee.mxid == mxid);
    });
  }

  Future<void> _createRoom() async {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      setState(() => _isNameMissing = true);
      _nameFocusNode.requestFocus();
      return;
    }

    setState(() {
      _isCreating = true;
      _createError = null;
    });

    final CreatedRoom room;
    try {
      room = await hub.createRoom(
        name: name,
        topic: _topicController.text.trimmedOrNull,
        roomAliasName: _aliasController.text.trimmedOrNull,
        inviteUserIds: _invitees.map((invitee) => invitee.mxid).toList(),
        joinRule: _joinRule,
        publishInDirectory: _publishInDirectory,
        isEncrypted: _isEncrypted,
        parentSpaceId: widget.parentSpace?.roomId,
      );
    } on HubException catch (error) {
      if (error.isSessionEnd) return;
      if (!mounted) return;
      final isAliasTaken = error.code == HubErrorCode.addressInUse;
      setState(() {
        _isCreating = false;
        _isAliasTaken = isAliasTaken;
        _createError = isAliasTaken ? null : error;
      });
      if (isAliasTaken) {
        _aliasFocusNode.requestFocus();
        _revealAliasField();
      }
      return;
    }
    if (!mounted) return;
    setState(() {
      _isCreating = false;
    });
    final parentSpace = widget.parentSpace;
    if (parentSpace != null && !room.addedToSpace) {
      // The room exists, so it is opened as usual rather than offered for
      // creating again.
      showErrorSnackBar(
        context,
        context.l10n.newRoomNotAddedToSpace(parentSpace.name),
        kind: ErrorVisibility.essential,
      );
    }
    Navigator.of(context).pop(room.roomId);
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final l10n = context.l10n;

    return Scaffold(
      appBar: AppBar(
        title: Text(switch (widget.parentSpace) {
          final space? => l10n.newRoomInSpaceTitle(space.name),
          null => l10n.newRoomTitle,
        }),
      ),
      body: ContentWidthPadding(
        padding: const EdgeInsets.all(16),
        builder: (context, padding) => SingleChildScrollView(
          padding: padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: CircleAvatar(
                  radius: 64,
                  backgroundColor: colorScheme.primaryContainer,
                  foregroundColor: colorScheme.onPrimaryContainer,
                  child: const Icon(Icons.groups_outlined, size: 64),
                ),
              ),
              const SizedBox(height: 20),
              TextField(
                controller: _nameController,
                focusNode: _nameFocusNode,
                textInputAction: TextInputAction.next,
                onChanged: (_) {
                  if (_isNameMissing) setState(() => _isNameMissing = false);
                },
                decoration: InputDecoration(
                  labelText: l10n.newRoomName,
                  errorText: _isNameMissing ? l10n.newRoomNameRequired : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _aliasController,
                focusNode: _aliasFocusNode,
                textInputAction: TextInputAction.next,
                onChanged: (_) {
                  if (_isAliasTaken) setState(() => _isAliasTaken = false);
                },
                decoration: InputDecoration(
                  labelText: l10n.newRoomAddress,
                  hintText: l10n.newRoomAddressHint,
                  prefixText: '#',
                  suffixText: _serverName == null ? null : ':$_serverName',
                  errorText: _isAliasTaken ? l10n.errorAddressInUse : null,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _topicController,
                minLines: 4,
                maxLines: 6,
                decoration: InputDecoration(
                  labelText: l10n.newRoomDescription,
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 16),
              _JoinRuleChoice(
                joinRule: _joinRule,
                onChanged: (joinRule) => setState(() {
                  _joinRule = joinRule;
                  if (joinRule == RoomJoinRule.invite) {
                    _publishInDirectory = false;
                  }
                }),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.newRoomPublish),
                subtitle: Text(l10n.newRoomPublishSubtitle),
                value: _publishInDirectory,
                // Nobody found through the directory could get into an
                // invite-only room.
                onChanged: _joinRule == RoomJoinRule.invite
                    ? null
                    : (value) => setState(() => _publishInDirectory = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(l10n.newRoomEncrypt),
                subtitle: Text(l10n.newRoomEncryptSubtitle),
                value: _isEncrypted,
                onChanged: (value) {
                  setState(() {
                    _isEncrypted = value;
                  });
                },
              ),
              const SizedBox(height: 12),
              ListenableBuilder(
                listenable: _search,
                builder: (context, _) => _InviteeSection(
                  invitees: _invitees,
                  searchResults: _search.items,
                  searchError: _search.error,
                  isSearching: _search.isLoading,
                  onRetrySearch: () => _search.retry(_sendInviteSearchRequest),
                  controller: _inviteSearchController,
                  onSearchChanged: _onInviteSearchChanged,
                  onAddInvitee: _addInvitee,
                  onRemoveInvitee: _removeInvitee,
                ),
              ),
              const SizedBox(height: 20),
              if (_createError case final error?) ...[
                InlineError(
                  hubErrorMessage(l10n, l10n.newRoomCreateFailed, error),
                ),
                const SizedBox(height: 12),
              ],
              FilledButton.icon(
                onPressed: _isCreating ? null : _createRoom,
                icon: _isCreating
                    ? const SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.add),
                label: Text(
                  _isCreating ? l10n.newRoomCreating : l10n.newRoomCreate,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Who may join the new room: only invited people, anyone who asks and is
/// let in by a member, or anyone.
class _JoinRuleChoice extends StatelessWidget {
  final RoomJoinRule joinRule;
  final ValueChanged<RoomJoinRule> onChanged;

  const _JoinRuleChoice({required this.joinRule, required this.onChanged});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    final options = [
      (
        RoomJoinRule.invite,
        l10n.roomSecurityJoinInvite,
        l10n.roomSecurityJoinInviteHelp,
      ),
      (
        RoomJoinRule.knock,
        l10n.roomSecurityJoinKnock,
        l10n.roomSecurityJoinKnockHelp,
      ),
      (
        RoomJoinRule.public,
        l10n.roomSecurityJoinPublic,
        l10n.roomSecurityJoinPublicHelp,
      ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.newRoomJoinRule,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        RadioGroup<RoomJoinRule>(
          groupValue: joinRule,
          onChanged: (value) {
            if (value != null) onChanged(value);
          },
          child: Column(
            children: [
              for (final (rule, title, help) in options)
                RadioListTile<RoomJoinRule>(
                  contentPadding: EdgeInsets.zero,
                  value: rule,
                  title: Text(title),
                  subtitle: Text(help),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _InviteeSection extends StatelessWidget {
  final List<DirectChatUserEntry> invitees;
  final List<DirectChatUserEntry> searchResults;
  final HubException? searchError;
  final bool isSearching;
  final VoidCallback onRetrySearch;
  final TextEditingController controller;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<DirectChatUserEntry> onAddInvitee;
  final ValueChanged<String> onRemoveInvitee;

  const _InviteeSection({
    required this.invitees,
    required this.searchResults,
    required this.searchError,
    required this.isSearching,
    required this.onRetrySearch,
    required this.controller,
    required this.onSearchChanged,
    required this.onAddInvitee,
    required this.onRemoveInvitee,
  });

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.newRoomInviteUsers,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        const SizedBox(height: 8),
        if (invitees.isNotEmpty) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: invitees
                .map(
                  (invitee) => InputChip(
                    label: Text(invitee.displayName),
                    onDeleted: () => onRemoveInvitee(invitee.mxid),
                  ),
                )
                .toList(),
          ),
          const SizedBox(height: 12),
        ],
        TextField(
          controller: controller,
          onChanged: onSearchChanged,
          decoration: InputDecoration(
            labelText: l10n.newRoomSearchInvitee,
            hintText: l10n.directChatSearchHint,
          ),
        ),
        const SizedBox(height: 8),
        _InviteeSearchResults(
          results: searchResults,
          error: searchError,
          isSearching: isSearching,
          onRetry: onRetrySearch,
          onAddInvitee: onAddInvitee,
        ),
      ],
    );
  }
}

class _InviteeSearchResults extends StatelessWidget {
  final List<DirectChatUserEntry> results;
  final HubException? error;
  final bool isSearching;
  final VoidCallback onRetry;
  final ValueChanged<DirectChatUserEntry> onAddInvitee;

  const _InviteeSearchResults({
    required this.results,
    required this.error,
    required this.isSearching,
    required this.onRetry,
    required this.onAddInvitee,
  });

  @override
  Widget build(BuildContext context) {
    final error = this.error;
    if (isSearching && results.isEmpty && error == null) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: DelayedProgressIndicator(),
      );
    }

    if (error != null && results.isEmpty) {
      return DirectorySearchError(error: error, onRetry: onRetry);
    }

    if (results.isEmpty) {
      return const SizedBox.shrink();
    }

    final resultCard = Card.filled(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: ListView.separated(
        shrinkWrap: true,
        physics: const NeverScrollableScrollPhysics(),
        itemCount: results.length,
        separatorBuilder: (context, index) => const Divider(height: 1),
        itemBuilder: (context, index) {
          final user = results[index];
          return ListTile(
            leading: const CircleAvatar(child: Icon(Icons.person_outline)),
            title: Text(user.displayName),
            subtitle: Text(user.mxid),
            trailing: const Icon(Icons.add),
            onTap: () => onAddInvitee(user),
          );
        },
      ),
    );
    if (error == null && !isSearching) {
      return resultCard;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (isSearching) const LinearProgressIndicator(),
        if (error != null) ...[
          DirectorySearchError(error: error, onRetry: onRetry),
          const SizedBox(height: 8),
        ],
        resultCard,
      ],
    );
  }
}
