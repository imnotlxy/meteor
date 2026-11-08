import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:meteor/services/app_data_directory.dart';

/// Where the notifications of ringing calls are written down while they are
/// up. They never expire by themselves, and an app that ends without taking
/// them back, by a crash or a hot restart, which ends no process the
/// notification server could tell of, leaves them up for good. So the next
/// run reads what an earlier one left, see [LeftoverNotifications].
abstract interface class NotificationRecord {
  /// What was last written, or nothing when it cannot be read.
  Future<List<String>> read();

  /// Replaces what is written. Failing to is not an error worth more than
  /// the notification that may then stay up.
  Future<void> write(List<String> entries);
}

/// A [NotificationRecord] in a file of the app's data directory.
class FileNotificationRecord implements NotificationRecord {
  /// [directory] resolves where the file is kept, the app's data directory
  /// unless given.
  FileNotificationRecord(
    this._fileName, {
    this._directory = AppDataDirectory.resolve,
  });

  final String _fileName;
  final Future<String> Function() _directory;

  late final Future<File> _file = _directory().then(
    (directory) => File('$directory${Platform.pathSeparator}$_fileName'),
  );

  @override
  Future<List<String>> read() async {
    try {
      final decoded = jsonDecode(await (await _file).readAsString());
      return decoded is List ? decoded.whereType<String>().toList() : [];
    } on FileSystemException {
      return [];
    } on FormatException {
      return [];
    }
  }

  @override
  Future<void> write(List<String> entries) async {
    try {
      final file = await _file;
      if (entries.isEmpty) {
        if (await file.exists()) await file.delete();
        return;
      }
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(entries), flush: true);
    } on FileSystemException {
      // The notifications this run shows it still takes back itself.
    }
  }
}

/// A run's view of a [NotificationRecord]: hands out what an earlier run
/// left once, and writes what this one shows only after reading that, so
/// that nothing left is overwritten before it is taken back.
class LeftoverNotifications {
  LeftoverNotifications(this._record);

  final NotificationRecord? _record;
  late final Future<List<String>> _earlier =
      _record?.read() ?? Future.value(const []);
  var _taken = false;

  /// What was last written by this run; unknown until it writes.
  List<String>? _saved;
  Future<void> _writing = Future.value();

  /// What an earlier run left, for the first caller only.
  Future<List<String>> take() async {
    final earlier = await _earlier;
    if (_taken) return const [];
    _taken = true;
    return earlier;
  }

  /// Writes down [entries] as what is up now, unless that is written already.
  Future<void> save(Iterable<String> entries) {
    final record = _record;
    final list = entries.toList(growable: false);
    final saved = _saved;
    if (record == null || (saved != null && _sameAs(saved, list))) {
      return _writing;
    }
    _saved = list;
    return _writing = _writing
        .then((_) => _earlier)
        .then((_) => record.write(list));
  }

  static bool _sameAs(List<String> a, List<String> b) =>
      a.length == b.length &&
      Iterable<int>.generate(a.length).every((i) => a[i] == b[i]);
}
