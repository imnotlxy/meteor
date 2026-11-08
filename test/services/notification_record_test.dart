import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/notification_record.dart';

import '../support/memory_notification_record.dart';

void main() {
  group('in a file', () {
    late Directory directory;
    late FileNotificationRecord record;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('meteor-record');
      record = FileNotificationRecord(
        'calls.json',
        directory: () async => '${directory.path}/meteor',
      );
    });

    tearDown(() => directory.delete(recursive: true));

    File file() => File('${directory.path}/meteor/calls.json');

    test('reads back what it wrote, and nothing before', () async {
      expect(await record.read(), isEmpty);

      await record.write(['a 1', 'b 2']);
      expect(await record.read(), ['a 1', 'b 2']);
    });

    test('leaves no file when nothing is up', () async {
      await record.write(['a 1']);
      await record.write([]);

      expect(file().existsSync(), isFalse);
      expect(await record.read(), isEmpty);
    });

    test('reads nothing from a file it cannot make sense of', () async {
      await file().create(recursive: true);
      await file().writeAsString('{not json');

      expect(await record.read(), isEmpty);
    });
  });

  group('a run', () {
    test('takes what an earlier run left even after it wrote its own, and '
        'only once', () async {
      final record = MemoryNotificationRecord(['left']);
      final leftovers = LeftoverNotifications(record);

      await leftovers.save(['mine']);

      expect(await leftovers.take(), ['left']);
      expect(await leftovers.take(), isEmpty);
      expect(record.entries, ['mine']);
    });

    test('writes only what differs from what it wrote last', () async {
      final record = MemoryNotificationRecord(['left']);
      final writes = <List<String>>[];
      record.writes.listen(writes.add);
      final leftovers = LeftoverNotifications(record);

      await leftovers.save([]);
      await leftovers.save([]);
      await leftovers.save(['mine']);

      expect(writes, [
        <String>[],
        ['mine'],
      ]);
    });
  });
}
