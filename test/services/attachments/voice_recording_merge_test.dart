import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:meteor/services/attachments/voice_recording_merge.dart';

Uint8List _fixture(String name) =>
    File('test/services/attachments/voice_fixtures/$name').readAsBytesSync();

class _OggPage {
  final int flags;
  final int granule;
  final int serial;
  final int sequence;
  final List<int> lacing;
  final Uint8List raw;

  _OggPage(
    this.flags,
    this.granule,
    this.serial,
    this.sequence,
    this.lacing,
    this.raw,
  );
}

List<_OggPage> _oggPages(Uint8List bytes) {
  final pages = <_OggPage>[];
  final data = ByteData.sublistView(bytes);
  var offset = 0;
  while (offset < bytes.length) {
    final segments = bytes[offset + 26];
    final lacing = bytes.sublist(offset + 27, offset + 27 + segments);
    final end = offset + 27 + segments + lacing.fold<int>(0, (a, b) => a + b);
    pages.add(
      _OggPage(
        bytes[offset + 5],
        data.getInt64(offset + 6, Endian.little),
        data.getUint32(offset + 14, Endian.little),
        data.getUint32(offset + 18, Endian.little),
        lacing,
        bytes.sublist(offset, end),
      ),
    );
    offset = end;
  }
  return pages;
}

int _oggPacketCount(Uint8List bytes) =>
    _oggPages(bytes)
        .expand((page) => page.lacing)
        .where((length) => length < 255)
        .length;

/// The straightforward bitwise form of the checksum in RFC 3533.
int _oggChecksum(Uint8List page) {
  final zeroed = Uint8List.fromList(page)..fillRange(22, 26, 0);
  var checksum = 0;
  for (final byte in zeroed) {
    checksum ^= byte << 24;
    for (var bit = 0; bit < 8; bit++) {
      checksum = checksum & 0x80000000 != 0
          ? ((checksum << 1) ^ 0x04c11db7) & 0xffffffff
          : (checksum << 1) & 0xffffffff;
    }
  }
  return checksum;
}

/// The payload of the first box called [type], searched depth first.
ByteData _mp4Box(Uint8List bytes, String type) {
  ByteData? search(int start, int end) {
    final data = ByteData.sublistView(bytes);
    var offset = start;
    while (offset + 8 <= end) {
      final size = data.getUint32(offset);
      final name = String.fromCharCodes(bytes, offset + 4, offset + 8);
      if (name == type) {
        return ByteData.sublistView(bytes, offset + 8, offset + size);
      }
      if (const {
        'moov',
        'trak',
        'mdia',
        'minf',
        'stbl',
        'edts',
      }.contains(name)) {
        final found = search(offset + 8, offset + size);
        if (found != null) {
          return found;
        }
      }
      offset += size;
    }
    return null;
  }

  return search(0, bytes.length)!;
}

int _mp4SampleCount(Uint8List bytes) => _mp4Box(bytes, 'stsz').getUint32(8);

int _mp4MediaDuration(Uint8List bytes) => _mp4Box(bytes, 'mdhd').getUint32(16);

void main() {
  group('joining Ogg Opus', () {
    late Uint8List first;
    late Uint8List second;
    late Uint8List joined;

    setUp(() {
      first = _fixture('a.ogg');
      second = _fixture('b.ogg');
      joined = joinVoiceRecordings(first, second);
    });

    test('keeps every audio packet behind one set of headers', () {
      expect(
        _oggPacketCount(joined),
        _oggPacketCount(first) + _oggPacketCount(second) - 2,
      );
      final pages = _oggPages(joined);
      expect(String.fromCharCodes(pages[0].raw, 28, 36), 'OpusHead');
      expect(String.fromCharCodes(pages[1].raw, 28, 36), 'OpusTags');
    });

    test('writes one valid logical stream', () {
      final pages = _oggPages(joined);
      expect(pages.first.flags & 2, 2);
      expect(pages.last.flags & 4, 4);
      expect(pages.skip(1).where((page) => page.flags & 2 != 0), isEmpty);
      expect(
        pages.take(pages.length - 1).where((page) => page.flags & 4 != 0),
        isEmpty,
      );
      expect(pages.map((page) => page.serial).toSet(), {pages.first.serial});
      expect(pages.map((page) => page.sequence), [
        for (var i = 0; i < pages.length; i++) i,
      ]);
      for (final page in pages) {
        final stored = ByteData.sublistView(page.raw)
            .getUint32(22, Endian.little);
        expect(stored, _oggChecksum(page.raw));
      }
    });

    test('says how long it plays', () {
      expect(
        voiceRecordingDuration(joined).inMilliseconds / 1000,
        closeTo(1.72, 0.001),
      );
    });

    test('runs for as long as both recordings', () {
      final granules = _oggPages(joined).map((page) => page.granule).toList();
      expect(granules, orderedEquals([...granules]..sort()));
      const preSkip = 312;
      final seconds = (granules.last - preSkip) / 48000;
      expect(seconds, closeTo(1.7, 0.05));
    });

    test('joins a joined recording again', () {
      final twice = joinVoiceRecordings(joined, second);
      expect((_oggPages(twice).last.granule - 312) / 48000, closeTo(2.4, 0.08));
    });
  });

  group('joining MP4 audio', () {
    late Uint8List first;
    late Uint8List second;
    late Uint8List joined;

    setUp(() {
      first = _fixture('a.m4a');
      second = _fixture('b.m4a');
      joined = joinVoiceRecordings(first, second);
    });

    test('keeps every sample with its size', () {
      expect(
        _mp4SampleCount(joined),
        _mp4SampleCount(first) + _mp4SampleCount(second),
      );
      final sizes = _mp4Box(joined, 'stsz');
      final firstSizes = _mp4Box(first, 'stsz');
      expect(sizes.getUint32(12), firstSizes.getUint32(12));
    });

    test('points its only chunk at the audio data', () {
      final offset = _mp4Box(joined, 'stco').getUint32(8);
      expect(String.fromCharCodes(joined, offset - 4, offset), 'mdat');
      final firstOffset = _mp4Box(first, 'stco').getUint32(8);
      expect(joined[offset], first[firstOffset]);
    });

    test('adds up the durations', () {
      expect(
        voiceRecordingDuration(joined).inMilliseconds / 1000,
        closeTo(1.746, 0.001),
      );
      expect(
        _mp4MediaDuration(joined),
        _mp4MediaDuration(first) + _mp4MediaDuration(second),
      );
      final seconds =
          _mp4Box(joined, 'mvhd').getUint32(16) /
          _mp4Box(joined, 'mvhd').getUint32(12);
      expect(seconds, closeTo(1.7, 0.05));
    });

    test('joins a joined recording again', () {
      final twice = joinVoiceRecordings(joined, second);
      expect(
        _mp4SampleCount(twice),
        _mp4SampleCount(joined) + _mp4SampleCount(second),
      );
    });
  });

  group('damaged files', () {
    final isDamaged = throwsA(isA<VoiceRecordingMergeException>());

    /// Joining may work out, since not every byte matters, but it never ends
    /// in anything but the one exception the page recovers from.
    void expectSurvives(Uint8List damaged, Uint8List other) {
      try {
        joinVoiceRecordings(damaged, other);
        voiceRecordingDuration(damaged);
      } on VoiceRecordingMergeException {
        return;
      }
    }

    void expectDamagedMp4(void Function(Uint8List file) damage) {
      final file = _fixture('a.m4a');
      damage(file);
      expect(() => joinVoiceRecordings(file, _fixture('b.m4a')), isDamaged);
      expect(() => joinVoiceRecordings(_fixture('b.m4a'), file), isDamaged);
    }

    test('an MP4 run of samples past all reason', () {
      expectDamagedMp4((file) {
        _mp4Box(file, 'stts').setUint32(8, 0xffffffff);
      });
    });

    test('MP4 sample counts past all reason', () {
      expectDamagedMp4((file) {
        _mp4Box(file, 'stsz').setUint32(8, 0xffffffff);
      });
      expectDamagedMp4((file) {
        _mp4Box(file, 'stsz')
          ..setUint32(4, 0xffffffff)
          ..setUint32(8, 0xffffffff);
      });
    });

    test('MP4 tables with more entries than their box holds', () {
      for (final table in ['stts', 'stsc', 'stco']) {
        expectDamagedMp4((file) {
          final box = _mp4Box(file, table);
          box.setUint32(4, box.getUint32(4) + 1);
        });
        expectDamagedMp4((file) {
          _mp4Box(file, table).setUint32(4, 0xffffffff);
        });
      }
    });

    test('an MP4 box running past its parent', () {
      expectDamagedMp4((file) {
        final stts = _mp4Box(file, 'stts');
        ByteData.sublistView(file).setUint32(stts.offsetInBytes - 8, 1 << 30);
      });
    });

    test('an MP4 sample outside the file', () {
      expectDamagedMp4((file) {
        _mp4Box(file, 'stco').setUint32(8, 0xfffffff0);
      });
    });

    test('an Ogg page without its capture pattern', () {
      final file = _fixture('a.ogg');
      file[_oggPages(file).first.raw.length] = 0;
      expect(() => joinVoiceRecordings(file, _fixture('b.ogg')), isDamaged);
    });

    test('an Ogg page that claims more than the file holds', () {
      final file = _fixture('a.ogg');
      final lastPage = file.length - _oggPages(file).last.raw.length;
      file[lastPage + 27] = 255;
      expect(() => joinVoiceRecordings(file, _fixture('b.ogg')), isDamaged);
    });

    test('files cut off anywhere', () {
      for (final (name, other) in [('a.ogg', 'b.ogg'), ('a.m4a', 'b.m4a')]) {
        final file = _fixture(name);
        final second = _fixture(other);
        for (var end = 0; end < file.length; end += 13) {
          expect(
            () => joinVoiceRecordings(
              Uint8List.sublistView(file, 0, end),
              second,
            ),
            isDamaged,
            reason: '$name cut at $end',
          );
        }
      }
    });

    test('files with random bytes changed', () {
      final random = Random(255);
      for (final (name, other) in [('a.ogg', 'b.ogg'), ('a.m4a', 'b.m4a')]) {
        final second = _fixture(other);
        for (var round = 0; round < 1500; round++) {
          final file = _fixture(name);
          final reach = min(file.length, 2000);
          for (var flip = 0; flip < 4; flip++) {
            final at = round.isEven
                ? random.nextInt(reach)
                : file.length - 1 - random.nextInt(reach);
            file[at] = random.nextBool() ? 0xff : random.nextInt(256);
          }
          expectSurvives(file, second);
        }
      }
    });
  });

  test('refuses recordings of different containers', () {
    expect(
      () => joinVoiceRecordings(_fixture('a.ogg'), _fixture('a.m4a')),
      throwsA(isA<VoiceRecordingMergeException>()),
    );
    expect(
      () => joinVoiceRecordings(_fixture('a.m4a'), _fixture('a.ogg')),
      throwsA(isA<VoiceRecordingMergeException>()),
    );
  });

  test('refuses what is no recording', () {
    expect(
      () => joinVoiceRecordings(Uint8List(64), Uint8List(64)),
      throwsA(isA<VoiceRecordingMergeException>()),
    );
  });
}
