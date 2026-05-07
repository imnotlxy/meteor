import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// New direct chat page with Matrix user directory search.
class NewDirectChatPage extends StatefulWidget {
  const NewDirectChatPage({super.key});

  @override
  State<NewDirectChatPage> createState() => _NewDirectChatPageState();
}

class _NewDirectChatPageState extends State<NewDirectChatPage> {
  String _query = '';
  late final StreamSubscription _usersSubscription;
  Timer? _searchDebounce;
  List<DirectChatUserEntry> _items = const [];
  bool _isLoading = false;

  @override
  void initState() {
    super.initState();
    _usersSubscription = DirectChatUsersResponse.rustSignalStream.listen((
      signalPack,
    ) {
      final response = signalPack.message;
      if (!mounted || response.query != _query.trim()) {
        return;
      }

      setState(() {
        _items = response.toUiModels();
        _isLoading = false;
      });
    });
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _usersSubscription.cancel();
    super.dispose();
  }

  void _onQueryChanged(String value) {
    setState(() {
      _query = value;
      _isLoading = true;
    });
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 250), _sendRequest);
  }

  void _sendRequest() {
    final query = _query.trim();
    if (query.isEmpty) {
      setState(() {
        _items = const [];
        _isLoading = false;
      });
      return;
    }
    RequestDirectChatUsers(query: query).sendSignalToRust();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('New Direct Chat')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              onChanged: _onQueryChanged,
              decoration: const InputDecoration(
                labelText: 'Search user',
                hintText: '@user:example.com or display name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(
              child: _isLoading
                  ? const Center(child: CircularProgressIndicator())
                  : ListView.separated(
                      itemCount: _items.length,
                      separatorBuilder: (context, index) =>
                          const Divider(height: 1),
                      itemBuilder: (context, index) {
                        final item = _items[index];
                        return ListTile(
                          leading: const CircleAvatar(
                            child: Icon(Icons.person_outline),
                          ),
                          title: Text(item.displayName),
                          subtitle: Text(item.mxid),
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
