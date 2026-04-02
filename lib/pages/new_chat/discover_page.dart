import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// Discover page for finding public rooms using mock data.
class DiscoverPage extends StatefulWidget {
  const DiscoverPage({super.key});

  @override
  State<DiscoverPage> createState() => _DiscoverPageState();
}

class _DiscoverPageState extends State<DiscoverPage> {
  late final TextEditingController _homeserverController;
  late final TextEditingController _queryController;
  late final StreamSubscription _discoverSubscription;
  Timer? _debounce;
  List<DiscoverRoomEntry> _results = const [];
  bool _isLoading = true;

  @override
  void initState() {
    super.initState();
    _homeserverController = TextEditingController(text: 'matrix.org');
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
    _homeserverController.addListener(_scheduleDiscoverRequest);
    _queryController.addListener(_scheduleDiscoverRequest);
    _sendDiscoverRequest();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _discoverSubscription.cancel();
    _homeserverController.dispose();
    _queryController.dispose();
    super.dispose();
  }

  String _normalizedHomeserver() {
    final homeserver = _homeserverController.text.trim();
    return homeserver.isEmpty ? 'matrix.org' : homeserver;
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
                hintText: 'matrix.org',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _queryController,
              decoration: const InputDecoration(
                labelText: 'Search keyword',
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
                        return ListTile(
                          leading: const CircleAvatar(
                            child: Icon(Icons.meeting_room_outlined),
                          ),
                          title: Text(item.name),
                          subtitle: Text(item.alias),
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
