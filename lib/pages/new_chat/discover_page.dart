import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Discover page for finding public rooms from Matrix room directories.
class DiscoverPage extends StatefulWidget {
  const DiscoverPage({super.key});

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  late final TextEditingController _homeserverController;
  late final TextEditingController _queryController;
  late final StreamSubscription _discoverSubscription;
  late final StreamSubscription _joinSubscription;
  Timer? _debounce;
  List<DiscoverRoomEntry> _results = const [];
  final Set<String> _pendingJoinIdentifiers = <String>{};
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _homeserverController = TextEditingController();
    _queryController = TextEditingController();
    _discoverSubscription = DiscoverRoomsResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted ||
          response.homeserver != _normalizedHomeserver() ||
          response.query != _queryController.text.trim()) {
        return;
      }

      setState(() {
        _results = response.toUiModels();
        _isLoading = false;
      });
    });
    _joinSubscription = JoinDiscoveredRoomResponse.rustSignalStream.listen((
      signalPack,
    ) {
      _handleJoinResponse(signalPack.message);
    });
    _homeserverController.addListener(_scheduleDiscoverRequest);
    _queryController.addListener(_scheduleDiscoverRequest);
    _sendDiscoverRequest();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _discoverSubscription.cancel();
    _joinSubscription.cancel();
    _homeserverController.dispose();
    _queryController.dispose();
    super.dispose();
  }

  String _normalizedHomeserver() {
    return _homeserverController.text.trim();
  }

  void _scheduleDiscoverRequest() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), _sendDiscoverRequest);
  }

  void _sendDiscoverRequest() {
    setState(() {
      _isLoading = true;
    });
    RequestDiscoverRooms(
      homeserver: _normalizedHomeserver(),
      query: _queryController.text.trim(),
    ).sendSignalToRust();
  }

  void _joinRoom(DiscoverRoomEntry room) {
    final identifier = _joinIdentifier(room);
    if (_pendingJoinIdentifiers.contains(identifier)) {
      return;
    }

    setState(() {
      _pendingJoinIdentifiers.add(identifier);
    });
    JoinDiscoveredRoomRequest(roomIdOrAlias: identifier).sendSignalToRust();
  }

  void _handleJoinResponse(JoinDiscoveredRoomResponse response) {
    if (!mounted || !_pendingJoinIdentifiers.contains(response.roomIdOrAlias)) {
      return;
    }

    setState(() {
      _pendingJoinIdentifiers.remove(response.roomIdOrAlias);
    });

    if (!response.success) {
      final message = response.error ?? 'Failed to join room';
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
      return;
    }

    RequestRoomList().sendSignalToRust();
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('Joined room')));
  }

  String _joinIdentifier(DiscoverRoomEntry room) {
    if (room.alias.isNotEmpty) {
      return room.alias;
    }
    return room.roomId;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Discover')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              controller: _homeserverController,
              decoration: const InputDecoration(
                labelText: 'Homeserver',
                hintText: 'Current homeserver',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _queryController,
              decoration: const InputDecoration(
                labelText: 'Search keyword',
                hintText: '#room:example.com, room name, or alias',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : ListView.separated(
                      itemCount: _results.length,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final item = _results[index];
                        final identifier = _joinIdentifier(item);
                        final isJoining = _pendingJoinIdentifiers.contains(
                          identifier,
                        );
                        return ListTile(
                          leading: const CircleAvatar(
                            child: Icon(Icons.meeting_room_outlined),
                          ),
                          title: Text(item.name),
                          subtitle: Text(item.alias),
                          trailing: FilledButton(
                            onPressed: isJoining ? null : () => _joinRoom(item),
                            child: isJoining
                                ? const SizedBox.square(
                                    dimension: 18,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Text('Join'),
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
