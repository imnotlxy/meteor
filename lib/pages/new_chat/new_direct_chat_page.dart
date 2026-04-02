import 'dart:async';

import 'package:flutter/material.dart';
import 'package:meteor/models/rust_mappers.dart';
import 'package:meteor/src/bindings/bindings.dart';

/// New direct chat page with a search input and mock result/recommendation lists.
///
/// When the search input is empty, a recommendation list is shown.
/// When the search input is not empty, a search result list is shown.
/// The list data is mock-only and does not filter by keyword for now.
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
  bool _isLoading = true;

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
    _sendRequest();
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
    RequestDirectChatUsers(query: _query.trim()).sendSignalToRust();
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
