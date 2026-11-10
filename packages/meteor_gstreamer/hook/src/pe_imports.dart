import 'dart:typed_data';

/// The names of the libraries a Windows executable or DLL ([image], a PE
/// file) loads when it is loaded itself, delay-loaded ones included.
///
/// Throws a [FormatException] when [image] is not a PE file.
List<String> peImports(Uint8List image) {
  final data = ByteData.sublistView(image);
  try {
    return _PeImage(image, data).imports();
  } on RangeError {
    throw const FormatException('Truncated PE file');
  }
}

const _importDirectory = 1;
const _delayImportDirectory = 13;

final class _PeImage {
  _PeImage(this._bytes, this._data);

  final Uint8List _bytes;
  final ByteData _data;
  late final int _optionalHeader;
  late final bool _is64Bit;
  final _sections = <({int address, int size, int fileOffset, int fileSize})>[];

  List<String> imports() {
    if (_bytes.length < 0x40 || _data.getUint16(0, Endian.little) != 0x5a4d) {
      throw const FormatException('Not a PE file');
    }
    final header = _data.getUint32(0x3c, Endian.little);
    if (_data.getUint32(header, Endian.little) != 0x4550) {
      throw const FormatException('Not a PE file');
    }
    final sectionCount = _data.getUint16(header + 6, Endian.little);
    final optionalHeaderSize = _data.getUint16(header + 20, Endian.little);
    _optionalHeader = header + 24;
    _is64Bit = switch (_data.getUint16(_optionalHeader, Endian.little)) {
      0x20b => true,
      0x10b => false,
      _ => throw const FormatException('Unknown PE optional header'),
    };
    final sectionTable = _optionalHeader + optionalHeaderSize;
    for (var index = 0; index < sectionCount; index++) {
      final section = sectionTable + index * 40;
      _sections.add((
        size: _data.getUint32(section + 8, Endian.little),
        address: _data.getUint32(section + 12, Endian.little),
        fileSize: _data.getUint32(section + 16, Endian.little),
        fileOffset: _data.getUint32(section + 20, Endian.little),
      ));
    }
    return [
      // Both tables end with an empty entry; the name is at a different
      // place in each.
      ..._names(_importDirectory, entrySize: 20, nameAt: 12),
      ..._names(_delayImportDirectory, entrySize: 32, nameAt: 4),
    ];
  }

  Iterable<String> _names(
    int directory, {
    required int entrySize,
    required int nameAt,
  }) sync* {
    final directories = _optionalHeader + (_is64Bit ? 112 : 96);
    final count = _data.getUint32(directories - 4, Endian.little);
    if (directory >= count) {
      return;
    }
    final address = _data.getUint32(directories + directory * 8, Endian.little);
    if (address == 0) {
      return;
    }
    for (var entry = _fileOffset(address); ; entry += entrySize) {
      final name = _data.getUint32(entry + nameAt, Endian.little);
      if (name == 0) {
        return;
      }
      yield _string(_fileOffset(name));
    }
  }

  int _fileOffset(int address) {
    for (final section in _sections) {
      final offset = address - section.address;
      if (offset >= 0 && offset < section.size && offset < section.fileSize) {
        return section.fileOffset + offset;
      }
    }
    throw const FormatException('PE address outside every section');
  }

  String _string(int offset) {
    final end = _bytes.indexOf(0, offset);
    if (end < 0) {
      throw const FormatException('Unterminated PE string');
    }
    return String.fromCharCodes(_bytes, offset, end);
  }
}
