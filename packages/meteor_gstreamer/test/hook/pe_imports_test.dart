import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../hook/src/pe_imports.dart';
import 'fake_pe.dart';

void main() {
  test('lists what a library imports, delay-loaded libraries included', () {
    final image = fakeDll(
      imports: ['KERNEL32.dll', 'glib-2.0-0.dll'],
      delayImports: ['avcodec-61.dll'],
    );

    expect(peImports(image), [
      'KERNEL32.dll',
      'glib-2.0-0.dll',
      'avcodec-61.dll',
    ]);
  });

  test('a library that imports nothing has no imports', () {
    expect(peImports(fakeDll()), isEmpty);
  });

  test('rejects what is not a PE file', () {
    expect(
      () => peImports(Uint8List.fromList(List.filled(256, 0x7f))),
      throwsFormatException,
    );
    expect(() => peImports(Uint8List(0)), throwsFormatException);
  });

  test('rejects a PE file cut off inside its import table', () {
    final image = fakeDll(imports: ['KERNEL32.dll']);

    expect(
      () => peImports(Uint8List.sublistView(image, 0, 0x200 + 8)),
      throwsFormatException,
    );
  });
}
