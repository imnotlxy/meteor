import 'dart:async';

import 'package:meteor/services/notification_record.dart';

/// A [NotificationRecord] that outlives the notifications instances of a
/// test, as the file does a run of the app.
class MemoryNotificationRecord implements NotificationRecord {
  MemoryNotificationRecord([this.entries = const []]);

  List<String> entries;
  final StreamController<List<String>> _writes = StreamController.broadcast(
    sync: true,
  );

  /// Each list written, as it is written.
  Stream<List<String>> get writes => _writes.stream;

  @override
  Future<List<String>> read() async => entries;

  @override
  Future<void> write(List<String> entries) async {
    this.entries = entries;
    _writes.add(entries);
  }
}
