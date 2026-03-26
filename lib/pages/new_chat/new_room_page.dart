import 'package:flutter/material.dart';

/// New room creation page for the room list "New Chat" flow.
class NewRoomPage extends StatelessWidget {
  const NewRoomPage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('New Room')),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Center(
              child: CircleAvatar(
                radius: 64,
                child: Icon(Icons.add_a_photo_outlined, size: 64),
              ),
            ),
            const SizedBox(height: 20),
            const TextField(
              decoration: InputDecoration(
                labelText: 'Room Name',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            const TextField(
              decoration: InputDecoration(
                labelText: 'Room Address',
                hintText: '#[THIS_PART]:matrix.org',
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 12),
            const TextField(
              minLines: 4,
              maxLines: 6,
              decoration: InputDecoration(
                labelText: 'Room Description',
                alignLabelWithHint: true,
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 20),
            ElevatedButton(onPressed: () {}, child: const Text('Next')),
          ],
        ),
      ),
    );
  }
}
