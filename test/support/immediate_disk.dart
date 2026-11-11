import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Does the file work under [directory] at once until the test ends, so that
/// a page's next step waits for no event the fake clock does not see. The
/// files are real; only their asynchronous calls complete without the event
/// loop. Isolates do not see this and keep the real disk.
void useImmediateDisk(String directory) {
  final previous = IOOverrides.current;
  IOOverrides.global = _ImmediateDisk(directory);
  addTearDown(() => IOOverrides.global = previous);
}

final class _ImmediateDisk extends IOOverrides {
  _ImmediateDisk(this._root);

  final String _root;

  bool _holds(String path) => path == _root || path.startsWith('$_root/');

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return _holds(path) ? _ImmediateFile(file) : file;
  }

  @override
  Directory createDirectory(String path) {
    final directory = super.createDirectory(path);
    return _holds(path) ? _ImmediateDirectory(directory) : directory;
  }
}

class _ImmediateFile implements File {
  _ImmediateFile(this._file);

  final File _file;

  @override
  String get path => _file.path;

  @override
  Future<bool> exists() => Future.value(_file.existsSync());

  @override
  bool existsSync() => _file.existsSync();

  @override
  Future<int> length() => Future.value(_file.lengthSync());

  @override
  int lengthSync() => _file.lengthSync();

  @override
  void writeAsBytesSync(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) => _file.writeAsBytesSync(bytes, mode: mode, flush: flush);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) {
    _file.deleteSync(recursive: recursive);
    return Future.value(this);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ImmediateDirectory implements Directory {
  _ImmediateDirectory(this._directory);

  final Directory _directory;

  @override
  String get path => _directory.path;

  @override
  Future<Directory> create({bool recursive = false}) {
    _directory.createSync(recursive: recursive);
    return Future.value(this);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
