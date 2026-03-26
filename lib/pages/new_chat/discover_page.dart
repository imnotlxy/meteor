import 'package:flutter/material.dart';

/// Discover page for finding public rooms using mock data.
class DiscoverPage extends StatelessWidget {
  const DiscoverPage({super.key});

  @override
  Widget build(BuildContext context) {
    final results = List.generate(
      8,
      (index) => (
        name: 'Mock Room ${index + 1}',
        alias: '#mock_room_${index + 1}:matrix.org',
      ),
    );

    return Scaffold(
      appBar: AppBar(title: const Text('Discover')),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            const TextField(
              decoration: InputDecoration(
                labelText: 'Homeserver',
                hintText: 'matrix.org',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            const TextField(
              decoration: InputDecoration(
                labelText: 'Search keyword',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 16),
            Expanded(
              child: ListView.separated(
                itemCount: results.length,
                separatorBuilder: (context, index) => const Divider(height: 1),
                itemBuilder: (context, index) {
                  final item = results[index];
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
