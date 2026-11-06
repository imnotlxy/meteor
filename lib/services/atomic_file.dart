import 'dart:io';
import 'dart:math';

final _random = Random.secure();

/// Replaces [file] with [contents] so that readers, and a process killed
/// mid-write, see either the old or the new contents and never a truncated
/// file: the bytes go to a sibling temp file first, which a same-directory
/// rename then swaps in. With [createDirectory] off, a missing directory fails
/// the write.
Future<void> writeFileAtomically(
  File file,
  String contents, {
  bool createDirectory = true,
}) async {
  if (createDirectory) {
    await file.parent.create(recursive: true);
  }
  // Linux runs several app instances side by side, so each write needs a temp
  // file no other writer can open, truncate or rename away from under it.
  final temp = await File('${file.path}.${_randomSuffix()}.tmp')
      .create(exclusive: true);
  try {
    await temp.writeAsString(contents, flush: true);
    await temp.rename(file.path);
  } catch (_) {
    // The temp file may hold secrets such as a pushkey, so it must not outlive
    // a failed write.
    await _deleteQuietly(temp);
    rethrow;
  }
}

String _randomSuffix() => List.generate(
  8,
  (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
).join();

Future<void> _deleteQuietly(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    return;
  }
}
