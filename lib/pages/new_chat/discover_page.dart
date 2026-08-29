import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';
import 'package:meteor/widgets/avatar.dart';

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
  late final FocusNode _homeserverFocusNode;
  List<DiscoverRoomEntry> _results = const [];
  final Set<String> _pendingJoinIdentifiers = <String>{};
  bool _isLoading = true;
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
    _homeserverFocusNode.dispose();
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
            SearchBar(
              controller: _queryController,
              hintText: 'Search rooms',
              leading: const Icon(Icons.search),
              trailing: [
                IconButton(
                  icon: Icon(Icons.close),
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
                        hintText: 'e.g. matrix.org',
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
                              ? 'Current server'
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
                          leading: Avatar(
                            name: item.name,
                            avatarUrl: item.avatarUrl,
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
