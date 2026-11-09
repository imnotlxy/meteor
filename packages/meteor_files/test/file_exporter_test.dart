import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:meteor_files/meteor_files.dart';

const _channel = MethodChannel('cc.lxy.meteor/file_exporter');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Future<Object?> Function(MethodCall call) answer;

  setUp(() {
    calls = [];
    messenger.setMockMethodCallHandler(_channel, (call) {
      calls.add(call);
      return answer(call);
    });
  });

  tearDown(() => messenger.setMockMethodCallHandler(_channel, null));

  Future<bool> export(String name) => FileExporter.exportFile(
    sourcePath: '/tmp/$name',
    fileName: name,
    mimeType: 'application/pdf',
  );

  test('hands the file over and reports whether it was saved', () async {
    answer = (_) async => true;
    expect(await export('a.pdf'), isTrue);
    expect(calls.single.method, 'exportFile');
    expect(calls.single.arguments, {
      'sourcePath': '/tmp/a.pdf',
      'fileName': 'a.pdf',
      'mimeType': 'application/pdf',
    });

    answer = (_) async => false;
    expect(await export('b.pdf'), isFalse);
    answer = (_) async => null;
    expect(await export('c.pdf'), isFalse);
  });

  test('platform error codes become typed errors', () async {
    const expected = {
      'invalid_file': FileExportError.invalidFile,
      'missing_file': FileExportError.missingFile,
      'export_in_progress': FileExportError.exportInProgress,
      'export_failed': FileExportError.failed,
      'anything_else': FileExportError.failed,
    };
    for (final MapEntry(key: code, value: error) in expected.entries) {
      answer = (_) async =>
          throw PlatformException(code: code, message: 'because $code');
      await expectLater(
        export('a.pdf'),
        throwsA(
          isA<FileExportException>()
              .having((e) => e.error, 'error', error)
              .having((e) => e.message, 'message', 'because $code'),
        ),
      );
    }
  });

  test('exports wait for the one before, even when it failed', () async {
    final first = Completer<Object?>();
    answer = (call) {
      final name = (call.arguments as Map)['fileName'];
      return name == 'first' ? first.future : Future.value(true);
    };

    final firstExport = export('first');
    final secondExport = export('second');
    await pumpEventQueue();
    expect(calls.map((call) => (call.arguments as Map)['fileName']), ['first']);

    first.completeError(PlatformException(code: 'export_failed'));
    await expectLater(firstExport, throwsA(isA<FileExportException>()));
    expect(await secondExport, isTrue);
    expect(calls, hasLength(2));
  });
}
