import 'dart:io';

/// Run by tests as a second process: says whether the file named by the
/// first argument can be locked right now, without waiting for it.
Future<void> main(List<String> arguments) async {
  final file = await File(arguments.single).open(mode: FileMode.append);
  try {
    await file.lock();
    stdout.writeln('free');
  } on FileSystemException {
    stdout.writeln('busy');
  } finally {
    await file.close();
  }
}
