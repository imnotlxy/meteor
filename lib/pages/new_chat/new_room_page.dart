import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/l10n/l10n.dart';
import 'package:meteor/models/discovery.dart';
import 'package:meteor/models/space.dart';
import 'package:meteor/services/native/hub.dart';
import 'package:meteor/widgets/error_snack_bar.dart';

/// Form for creating non-DM Matrix rooms with optional initial invitees.
class NewRoomPage extends StatefulWidget {
  /// The space the new room is created in, if any.
  final SpaceRoom? parentSpace;

  const NewRoomPage({super.key, this.parentSpace});

  @override
  State<NewRoomPage> createState() => _NewRoomPageState();
}

class _NewRoomPageState extends State<NewRoomPage> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _aliasController = TextEditingController();
  final TextEditingController _topicController = TextEditingController();
  final TextEditingController _inviteSearchController = TextEditingController();
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _searchResults = const [];
  final List<DirectChatUserEntry> _invitees = [];
  bool _isPublic = false;
  bool _isEncrypted = true;
  bool _isCreating = false;
  bool _isSearching = false;

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _nameController.dispose();
    _aliasController.dispose();
    _topicController.dispose();
    _inviteSearchController.dispose();
    super.dispose();
  }

  void _onInviteSearchChanged(String value) {
    setState(() {
      _isSearching = value.trim().isNotEmpty;
    });
    _searchDebounce?.cancel();
    _searchDebounce = Timer(
      const Duration(milliseconds: 250),
      _sendInviteSearchRequest,
    );
  }

  Future<void> _sendInviteSearchRequest() async {
    final query = _inviteSearchController.text.trim();
    if (query.isEmpty) {
      setState(() {
        _searchResults = const [];
        _isSearching = false;
      });
      return;
    }

    final List<DirectChatUserEntry> results;
    try {
      results = await Hub.searchDirectChatUsers(query);
    } on HubException {
      return;
    }
    if (!mounted || query != _inviteSearchController.text.trim()) {
      return;
    }
    setState(() {
      _searchResults = results;
      _isSearching = false;
    });
  }

  void _addInvitee(DirectChatUserEntry user) {
    if (_invitees.any((invitee) => invitee.mxid == user.mxid)) {
      return;
    }

    setState(() {
      _invitees.add(user);
      _inviteSearchController.clear();
      _searchResults = const [];
      _isSearching = false;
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
      showErrorSnackBar(
        context,
        context.l10n.newRoomNameRequired,
        kind: ErrorVisibility.essential,
      );
      return;
    }

    setState(() {
      _isCreating = true;
    });

    final String roomId;
    try {
      roomId = await Hub.createRoom(
        name: name,
        topic: _optionalText(_topicController),
        roomAliasName: _optionalText(_aliasController),
        inviteUserIds: _invitees.map((invitee) => invitee.mxid).toList(),
        isPublic: _isPublic,
        isEncrypted: _isEncrypted,
        parentSpaceId: widget.parentSpace?.roomId,
      );
    } on HubException catch (error) {
      if (!mounted) return;
      setState(() {
        _isCreating = false;
      });
      showHubErrorSnackBar(
        context,
        context.l10n.newRoomCreateFailed,
        error,
        kind: ErrorVisibility.essential,
      );
      return;
    }
    if (!mounted) return;
    setState(() {
      _isCreating = false;
    });
    Navigator.of(context).pop(roomId);
  }

  String? _optionalText(TextEditingController controller) {
    final text = controller.text.trim();
    return text.isEmpty ? null : text;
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
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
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
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(labelText: l10n.newRoomName),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _aliasController,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: l10n.newRoomAddress,
                hintText: l10n.newRoomAddressHint,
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
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(l10n.newRoomPublish),
              subtitle: Text(l10n.newRoomPublishSubtitle),
              value: _isPublic,
              onChanged: (value) {
                setState(() {
                  _isPublic = value;
                });
              },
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
            _InviteeSection(
              invitees: _invitees,
              searchResults: _searchResults,
              isSearching: _isSearching,
              controller: _inviteSearchController,
              onSearchChanged: _onInviteSearchChanged,
              onAddInvitee: _addInvitee,
              onRemoveInvitee: _removeInvitee,
            ),
            const SizedBox(height: 20),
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
    );
  }
}

class _InviteeSection extends StatelessWidget {
  final List<DirectChatUserEntry> invitees;
  final List<DirectChatUserEntry> searchResults;
  final bool isSearching;
  final TextEditingController controller;
  final ValueChanged<String> onSearchChanged;
  final ValueChanged<DirectChatUserEntry> onAddInvitee;
  final ValueChanged<String> onRemoveInvitee;

  const _InviteeSection({
    required this.invitees,
    required this.searchResults,
    required this.isSearching,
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
          isSearching: isSearching,
          onAddInvitee: onAddInvitee,
        ),
      ],
    );
  }
}

class _InviteeSearchResults extends StatelessWidget {
  final List<DirectChatUserEntry> results;
  final bool isSearching;
  final ValueChanged<DirectChatUserEntry> onAddInvitee;

  const _InviteeSearchResults({
    required this.results,
    required this.isSearching,
    required this.onAddInvitee,
  });

  @override
  Widget build(BuildContext context) {
    if (isSearching) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Center(child: CircularProgressIndicator()),
      );
    }

    if (results.isEmpty) {
      return const SizedBox.shrink();
    }

    return Card.filled(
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
  }
}
