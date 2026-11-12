import 'dart:convert';
import 'dart:io';

/// Run by tests as a second process: locks the file named by the first
/// argument, says `held`, answers every line it is sent with `still held`,
/// and lets go when its input ends.
Future<void> main(List<String> arguments) async {
  final file = await File(arguments.single).open(mode: FileMode.append);
  await file.lock(FileLock.blockingExclusive);
  stdout.writeln('held');
  await for (final _
      in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
    stdout.writeln('still held');
  }
  await file.close();
}
