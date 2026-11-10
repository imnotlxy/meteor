import 'dart:convert';
import 'dart:typed_data';

/// A 64-bit Windows DLL with nothing but headers and import tables naming
/// [imports] and [delayImports].
Uint8List fakeDll({
  List<String> imports = const [],
  List<String> delayImports = const [],
}) {
  const headerSize = 0x200;
  const sectionAddress = 0x1000;
  const optionalHeader = 0x40 + 24;
  const optionalHeaderSize = 240;
  final section = BytesBuilder();
  final importTable = (imports.length + 1) * 20;
  final delayTable = (delayImports.length + 1) * 32;
  final names = BytesBuilder();
  final nameAddresses = <int>[];
  for (final name in [...imports, ...delayImports]) {
    nameAddresses.add(sectionAddress + importTable + delayTable + names.length);
    names
      ..add(ascii.encode(name))
      ..addByte(0);
  }
  for (var index = 0; index <= imports.length; index++) {
    final entry = ByteData(20);
    if (index < imports.length) {
      entry.setUint32(12, nameAddresses[index], Endian.little);
    }
    section.add(entry.buffer.asUint8List());
  }
  for (var index = 0; index <= delayImports.length; index++) {
    final entry = ByteData(32);
    if (index < delayImports.length) {
      entry.setUint32(4, nameAddresses[imports.length + index], Endian.little);
    }
    section.add(entry.buffer.asUint8List());
  }
  section.add(names.takeBytes());
  final body = section.takeBytes();

  final header = ByteData(headerSize)
    ..setUint16(0, 0x5a4d, Endian.little)
    ..setUint32(0x3c, 0x40, Endian.little)
    ..setUint32(0x40, 0x4550, Endian.little)
    ..setUint16(0x40 + 6, 1, Endian.little)
    ..setUint16(0x40 + 20, optionalHeaderSize, Endian.little)
    ..setUint16(optionalHeader, 0x20b, Endian.little)
    ..setUint32(optionalHeader + 108, 16, Endian.little);
  const directories = optionalHeader + 112;
  if (imports.isNotEmpty) {
    header.setUint32(directories + 1 * 8, sectionAddress, Endian.little);
  }
  if (delayImports.isNotEmpty) {
    header.setUint32(
      directories + 13 * 8,
      sectionAddress + importTable,
      Endian.little,
    );
  }
  const sectionTable = optionalHeader + optionalHeaderSize;
  header
    ..setUint32(sectionTable + 8, body.length, Endian.little)
    ..setUint32(sectionTable + 12, sectionAddress, Endian.little)
    ..setUint32(sectionTable + 16, body.length, Endian.little)
    ..setUint32(sectionTable + 20, headerSize, Endian.little);
  return Uint8List.fromList([...header.buffer.asUint8List(), ...body]);
}
