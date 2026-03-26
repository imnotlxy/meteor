import 'package:flutter/material.dart';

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

  @override
  Widget build(BuildContext context) {
    final hasInput = _query.trim().isNotEmpty;
    final items = hasInput ? _mockSearchResults : _mockRecommendations;

    return Scaffold(
      appBar: AppBar(title: const Text('New Direct Chat')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            TextField(
              onChanged: (value) => setState(() => _query = value),
              decoration: const InputDecoration(
                labelText: 'Search user',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(
              child: ListView.separated(
                itemCount: items.length,
                separatorBuilder: (context, index) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final item = items[index];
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

class _DirectChatUser {
  final String displayName;
  final String mxid;

  const _DirectChatUser({required this.displayName, required this.mxid});
}

const List<_DirectChatUser> _mockRecommendations = [
  _DirectChatUser(
    displayName: 'Recommended User 1',
    mxid: '@recommended_user_1:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 2',
    mxid: '@recommended_user_2:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 3',
    mxid: '@recommended_user_3:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 4',
    mxid: '@recommended_user_4:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 5',
    mxid: '@recommended_user_5:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 6',
    mxid: '@recommended_user_6:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 7',
    mxid: '@recommended_user_7:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 8',
    mxid: '@recommended_user_8:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 9',
    mxid: '@recommended_user_9:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Recommended User 10',
    mxid: '@recommended_user_10:matrix.org',
  ),
];

const List<_DirectChatUser> _mockSearchResults = [
  _DirectChatUser(
    displayName: 'Search User 1',
    mxid: '@search_user_1:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 2',
    mxid: '@search_user_2:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 3',
    mxid: '@search_user_3:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 4',
    mxid: '@search_user_4:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 5',
    mxid: '@search_user_5:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 6',
    mxid: '@search_user_6:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 7',
    mxid: '@search_user_7:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 8',
    mxid: '@search_user_8:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 9',
    mxid: '@search_user_9:matrix.org',
  ),
  _DirectChatUser(
    displayName: 'Search User 10',
    mxid: '@search_user_10:matrix.org',
  ),
];
