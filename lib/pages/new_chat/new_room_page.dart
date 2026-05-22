import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Form for creating non-DM Matrix rooms with optional initial invitees.
class NewRoomPage extends StatefulWidget {
  const NewRoomPage({super.key});

  @override
  State<NewRoomPage> createState() => _NewRoomPageState();
}

class _NewRoomPageState extends State<NewRoomPage> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _aliasController = TextEditingController();
  final TextEditingController _topicController = TextEditingController();
  final TextEditingController _inviteSearchController = TextEditingController();
  late final StreamSubscription _createRoomSubscription;
  late final StreamSubscription _usersSubscription;
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _searchResults = const [];
  final List<DirectChatUserEntry> _invitees = [];
  bool _isPublic = false;
  bool _isEncrypted = true;
  bool _isCreating = false;
  bool _isSearching = false;

  @override
  void initState() {
    super.initState();
    _createRoomSubscription = CreateRoomResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || !_isCreating) {
        return;
      }

      setState(() {
        _isCreating = false;
      });

      if (!response.success) {
        final error = response.error ?? 'Failed to create room';
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text(error)));
        return;
      }

      RequestRoomList().sendSignalToRust();
      Navigator.of(context).pop(response.roomId);
    });
    _usersSubscription = DirectChatUsersResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.query != _inviteSearchController.text.trim()) {
        return;
      }

      setState(() {
        _searchResults = response.toUiModels();
        _isSearching = false;
      });
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _createRoomSubscription.cancel();
    _usersSubscription.cancel();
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

  void _sendInviteSearchRequest() {
    final query = _inviteSearchController.text.trim();
    if (query.isEmpty) {
      setState(() {
        _searchResults = const [];
        _isSearching = false;
      });
      return;
    }

    RequestDirectChatUsers(query: query).sendSignalToRust();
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

  void _createRoom() {
    final name = _nameController.text.trim();
    if (name.isEmpty) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('Room name is required')));
      return;
    }

    setState(() {
      _isCreating = true;
    });

    CreateRoomRequest(
      name: name,
      topic: _optionalText(_topicController),
      roomAliasName: _optionalText(_aliasController),
      inviteUserIds: _invitees.map((invitee) => invitee.mxid).toList(),
      isPublic: _isPublic,
      isEncrypted: _isEncrypted,
    ).sendSignalToRust();
  }

  String? _optionalText(TextEditingController controller) {
    final text = controller.text.trim();
    return text.isEmpty ? null : text;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(title: const Text('New Room')),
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
              decoration: const InputDecoration(
                labelText: 'Room Name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _aliasController,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: 'Room Address',
                hintText: 'local-part or #local-part:server',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _topicController,
              minLines: 4,
              maxLines: 6,
              decoration: const InputDecoration(
                labelText: 'Room Description',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Publish in room directory'),
              subtitle: const Text('Private rooms are invite-only by default.'),
              value: _isPublic,
              onChanged: (value) {
                setState(() {
                  _isPublic = value;
                });
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Encrypt messages'),
              subtitle: const Text(
                'Encryption cannot usually be disabled after room creation.',
              ),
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
              label: Text(_isCreating ? 'Creating…' : 'Create Room'),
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
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Invite users', style: Theme.of(context).textTheme.titleSmall),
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
          decoration: const InputDecoration(
            labelText: 'Search user to invite',
            hintText: '@user:example.com or display name',
            border: OutlineInputBorder(),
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

    return Card(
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
