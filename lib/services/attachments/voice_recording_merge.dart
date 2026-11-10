import 'dart:io';
import 'dart:typed_data';

/// Joins the segments of a paused voice recording into one file.
///
/// A recording is stopped when paused, because neither Ogg nor MP4 can be
/// played back before the recorder finished the file, so continuing it leaves
/// two finished files of the same format. Their packets are moved into a new
/// container without decoding anything: Ogg Opus on most platforms, MP4 with
/// AAC where Opus is not available.

/// The two files cannot be joined: one is damaged, or they differ in format.
class VoiceRecordingMergeException implements Exception {
  final String message;

  const VoiceRecordingMergeException(this.message);

  @override
  String toString() => 'VoiceRecordingMergeException: $message';
}

/// Writes [firstPath] followed by [secondPath] to [outputPath] and returns how
/// long the result plays. Reads and writes whole files, so call it off the UI
/// isolate.
Future<Duration> mergeVoiceRecordings({
  required String firstPath,
  required String secondPath,
  required String outputPath,
}) async {
  final first = await File(firstPath).readAsBytes();
  final second = await File(secondPath).readAsBytes();
  final joined = joinVoiceRecordings(first, second);
  await File(outputPath).writeAsBytes(joined);
  return voiceRecordingDuration(joined);
}

/// How long the recording at [path] plays. Reads the whole file, so call it
/// off the UI isolate.
Future<Duration> measureVoiceRecording(String path) async =>
    voiceRecordingDuration(await File(path).readAsBytes());

/// How long [recording] plays, as its container says.
Duration voiceRecordingDuration(Uint8List recording) {
  if (_hasTag(recording, 0, 'OggS')) {
    return _OggOpusStream.parse(recording).duration;
  }
  if (_hasTag(recording, 4, 'ftyp')) {
    return _Mp4AudioTrack.parse(recording).duration;
  }
  throw const VoiceRecordingMergeException('unknown container');
}

/// The recording [first] followed by [second], in their common container.
Uint8List joinVoiceRecordings(Uint8List first, Uint8List second) {
  if (_hasTag(first, 0, 'OggS')) {
    return _joinOggOpus(first, second);
  }
  if (_hasTag(first, 4, 'ftyp')) {
    return _joinMp4Audio(first, second);
  }
  throw const VoiceRecordingMergeException('unknown container');
}

bool _hasTag(Uint8List bytes, int offset, String tag) {
  if (bytes.length < offset + tag.length) {
    return false;
  }
  for (var i = 0; i < tag.length; i++) {
    if (bytes[offset + i] != tag.codeUnitAt(i)) {
      return false;
    }
  }
  return true;
}

// Ogg Opus, RFC 7845.

const _oggPageHeaderSize = 27;
const _oggMaxSegmentsPerPage = 255;
const _oggFlagBeginOfStream = 2;
const _oggFlagEndOfStream = 4;

/// About what encoders write: long pages save little more, and a player seeks
/// by page.
const _oggPageSamples = _opusSampleRate;

/// Ogg Opus counts in this rate whatever the rate of the recording.
const _opusSampleRate = 48000;

class _OggOpusStream {
  final int serial;
  final Uint8List head;
  final Uint8List tags;
  final List<Uint8List> audio;
  final int lastGranule;

  _OggOpusStream({
    required this.serial,
    required this.head,
    required this.tags,
    required this.audio,
    required this.lastGranule,
  });

  int get channels => head[9];
  int get channelMapping => head[18];
  int get preSkip => ByteData.sublistView(head).getUint16(10, Endian.little);

  Duration get duration => Duration(
    microseconds: (lastGranule - preSkip) * 1000000 ~/ _opusSampleRate,
  );

  factory _OggOpusStream.parse(Uint8List bytes) {
    final data = ByteData.sublistView(bytes);
    final packets = <Uint8List>[];
    final packet = BytesBuilder(copy: false);
    int? serial;
    var lastGranule = 0;
    var offset = 0;
    while (offset + _oggPageHeaderSize <= bytes.length) {
      if (!_hasTag(bytes, offset, 'OggS')) {
        throw const VoiceRecordingMergeException('broken Ogg page');
      }
      final segments = bytes[offset + 26];
      final bodyStart = offset + _oggPageHeaderSize + segments;
      if (bodyStart > bytes.length) {
        throw const VoiceRecordingMergeException('cut off Ogg page');
      }
      serial ??= data.getUint32(offset + 14, Endian.little);
      final granule = data.getInt64(offset + 6, Endian.little);
      if (granule > 0) {
        lastGranule = granule;
      }
      var cursor = bodyStart;
      for (var i = 0; i < segments; i++) {
        final length = bytes[offset + _oggPageHeaderSize + i];
        if (cursor + length > bytes.length) {
          throw const VoiceRecordingMergeException('cut off Ogg page');
        }
        packet.add(Uint8List.sublistView(bytes, cursor, cursor + length));
        cursor += length;
        if (length < 255) {
          packets.add(packet.takeBytes());
        }
      }
      offset = cursor;
    }
    if (offset != bytes.length || packet.isNotEmpty) {
      throw const VoiceRecordingMergeException('cut off Ogg stream');
    }
    if (serial == null ||
        packets.length < 3 ||
        !_hasTag(packets[0], 0, 'OpusHead') ||
        packets[0].length < 19 ||
        !_hasTag(packets[1], 0, 'OpusTags')) {
      throw const VoiceRecordingMergeException('not an Ogg Opus stream');
    }
    return _OggOpusStream(
      serial: serial,
      head: packets[0],
      tags: packets[1],
      audio: packets.sublist(2),
      lastGranule: lastGranule,
    );
  }
}

/// How many 48 kHz samples [packet] decodes to, from its table of contents
/// byte (RFC 6716, section 3.1).
int _opusPacketSamples(Uint8List packet) {
  if (packet.isEmpty) {
    return 0;
  }
  final toc = packet[0];
  final config = toc >> 3;
  final int frameSamples;
  if (config < 12) {
    frameSamples = const [480, 960, 1920, 2880][config & 3];
  } else if (config < 16) {
    frameSamples = const [480, 960][config & 1];
  } else {
    frameSamples = const [120, 240, 480, 960][config & 3];
  }
  final int frames;
  switch (toc & 3) {
    case 0:
      frames = 1;
    case 1:
    case 2:
      frames = 2;
    default:
      if (packet.length < 2) {
        throw const VoiceRecordingMergeException('broken Opus packet');
      }
      frames = packet[1] & 0x3f;
  }
  return frameSamples * frames;
}

Uint8List _joinOggOpus(Uint8List firstBytes, Uint8List secondBytes) {
  final first = _OggOpusStream.parse(firstBytes);
  final second = _OggOpusStream.parse(secondBytes);
  if (first.channels != second.channels ||
      first.channelMapping != second.channelMapping) {
    throw const VoiceRecordingMergeException('different Opus channels');
  }

  final writer = _OggWriter(first.serial);
  writer.writePage([first.head], granule: 0, flags: _oggFlagBeginOfStream);
  writer.writePage([first.tags], granule: 0);

  var samples = 0;
  var pageStart = 0;
  var pageSegments = 0;
  final page = <Uint8List>[];
  final audio = [...first.audio, ...second.audio];

  // The positions are counted anew rather than shifted: the end of the first
  // stream may claim fewer samples than its packets hold, and the decoder
  // would take that for a gap in the middle of the joined stream.
  var secondSamples = 0;
  for (final packet in second.audio) {
    secondSamples += _opusPacketSamples(packet);
  }
  final endTrim = (secondSamples - second.lastGranule).clamp(0, secondSamples);

  for (var i = 0; i < audio.length; i++) {
    final packet = audio[i];
    final segments = _oggLacing(packet).length;
    if (pageSegments + segments > _oggMaxSegmentsPerPage) {
      writer.writePage(page, granule: samples);
      page.clear();
      pageStart = samples;
      pageSegments = 0;
    }
    page.add(packet);
    pageSegments += segments;
    samples += _opusPacketSamples(packet);
    final isLast = i == audio.length - 1;
    if (isLast) {
      writer.writePage(
        page,
        granule: samples - endTrim,
        flags: _oggFlagEndOfStream,
      );
    } else if (samples - pageStart >= _oggPageSamples) {
      writer.writePage(page, granule: samples);
      page.clear();
      pageStart = samples;
      pageSegments = 0;
    }
  }
  return writer.takeBytes();
}

List<int> _oggLacing(Uint8List packet) {
  final fullSegments = packet.length ~/ 255;
  if (fullSegments >= _oggMaxSegmentsPerPage) {
    throw const VoiceRecordingMergeException('Ogg packet too long');
  }
  return [...List.filled(fullSegments, 255), packet.length % 255];
}

class _OggWriter {
  final int serial;
  final BytesBuilder _output = BytesBuilder(copy: false);
  int _sequence = 0;

  _OggWriter(this.serial);

  void writePage(
    List<Uint8List> packets, {
    required int granule,
    int flags = 0,
  }) {
    final lacing = [for (final packet in packets) ..._oggLacing(packet)];
    if (lacing.length > _oggMaxSegmentsPerPage) {
      throw const VoiceRecordingMergeException('Ogg packet too long');
    }
    final bodySize = packets.fold(0, (size, packet) => size + packet.length);
    final page = Uint8List(_oggPageHeaderSize + lacing.length + bodySize);
    final data = ByteData.sublistView(page);
    page.setAll(0, 'OggS'.codeUnits);
    page[5] = flags;
    data.setInt64(6, granule, Endian.little);
    data.setUint32(14, serial, Endian.little);
    data.setUint32(18, _sequence++, Endian.little);
    page[26] = lacing.length;
    page.setAll(_oggPageHeaderSize, lacing);
    var offset = _oggPageHeaderSize + lacing.length;
    for (final packet in packets) {
      page.setAll(offset, packet);
      offset += packet.length;
    }
    data.setUint32(22, _oggChecksum(page), Endian.little);
    _output.add(page);
  }

  Uint8List takeBytes() => _output.takeBytes();
}

final Uint32List _oggChecksumTable = () {
  final table = Uint32List(256);
  for (var i = 0; i < 256; i++) {
    var remainder = i << 24;
    for (var bit = 0; bit < 8; bit++) {
      remainder = remainder & 0x80000000 != 0
          ? (remainder << 1) ^ 0x04c11db7
          : remainder << 1;
    }
    table[i] = remainder & 0xffffffff;
  }
  return table;
}();

int _oggChecksum(Uint8List page) {
  var checksum = 0;
  for (final byte in page) {
    checksum =
        ((checksum << 8) & 0xffffffff) ^
        _oggChecksumTable[((checksum >> 24) & 0xff) ^ byte];
  }
  return checksum;
}

// MP4, ISO/IEC 14496-12: a single audio track without fragments.

class _Mp4Box {
  final String type;
  final int start;
  final int contentStart;
  final int end;

  const _Mp4Box(this.type, this.start, this.contentStart, this.end);
}

List<_Mp4Box> _mp4Boxes(Uint8List bytes, int start, int end) {
  final data = ByteData.sublistView(bytes);
  final boxes = <_Mp4Box>[];
  var offset = start;
  while (offset + 8 <= end) {
    var size = data.getUint32(offset);
    var headerSize = 8;
    if (size == 1) {
      if (offset + 16 > end) {
        throw const VoiceRecordingMergeException('broken MP4 box');
      }
      size = data.getUint64(offset + 8);
      headerSize = 16;
    } else if (size == 0) {
      size = end - offset;
    }
    if (size < headerSize || size > end - offset) {
      throw const VoiceRecordingMergeException('broken MP4 box');
    }
    final type = String.fromCharCodes(bytes, offset + 4, offset + 8);
    boxes.add(_Mp4Box(type, offset, offset + headerSize, offset + size));
    offset += size;
  }
  return boxes;
}

_Mp4Box _mp4Child(Uint8List bytes, _Mp4Box parent, String type) {
  for (final box in _mp4Boxes(bytes, parent.contentStart, parent.end)) {
    if (box.type == type) {
      return box;
    }
  }
  throw VoiceRecordingMergeException('MP4 box $type missing');
}

_Mp4Box? _mp4OptionalChild(Uint8List bytes, _Mp4Box parent, String type) {
  for (final box in _mp4Boxes(bytes, parent.contentStart, parent.end)) {
    if (box.type == type) {
      return box;
    }
  }
  return null;
}

/// The fields of a box. Nothing in a file vouches for them, so every read and
/// every table is held to the end of the box.
class _Mp4Fields {
  final ByteData _data;

  _Mp4Fields(Uint8List bytes, _Mp4Box box)
    : _data = ByteData.sublistView(bytes, box.contentStart, box.end);

  void require(int end) {
    if (end > _data.lengthInBytes) {
      throw const VoiceRecordingMergeException('MP4 box too short');
    }
  }

  void requireTable(int start, int entries, int entrySize) =>
      require(start + entries * entrySize);

  int uint8(int at) {
    require(at + 1);
    return _data.getUint8(at);
  }

  int uint32(int at) {
    require(at + 4);
    return _data.getUint32(at);
  }

  int uint64(int at) {
    require(at + 8);
    final value = _data.getUint64(at);
    if (value < 0) {
      throw const VoiceRecordingMergeException('MP4 value out of range');
    }
    return value;
  }
}

class _Mp4Sample {
  final int offset;
  final int size;
  final int duration;

  const _Mp4Sample(this.offset, this.size, this.duration);
}

/// Where the fields of the first audio sample entry end in its stsd box.
const _mp4AudioEntryEnd = 44;

class _Mp4AudioTrack {
  final Uint8List bytes;
  final _Mp4Box ftyp;
  final _Mp4Box moov;
  final _Mp4Box stsd;
  final int mediaTimescale;
  final int movieTimescale;
  final List<_Mp4Sample> samples;

  _Mp4AudioTrack({
    required this.bytes,
    required this.ftyp,
    required this.moov,
    required this.stsd,
    required this.mediaTimescale,
    required this.movieTimescale,
    required this.samples,
  });

  factory _Mp4AudioTrack.parse(Uint8List bytes) {
    final topLevel = _mp4Boxes(bytes, 0, bytes.length);
    final ftyp = topLevel.firstWhere(
      (box) => box.type == 'ftyp',
      orElse: () => throw const VoiceRecordingMergeException('no ftyp'),
    );
    final moov = topLevel.firstWhere(
      (box) => box.type == 'moov',
      orElse: () => throw const VoiceRecordingMergeException('no moov'),
    );
    final tracks = _mp4Boxes(
      bytes,
      moov.contentStart,
      moov.end,
    ).where((box) => box.type == 'trak').toList();
    if (tracks.length != 1) {
      throw const VoiceRecordingMergeException('expected one MP4 track');
    }
    final mdia = _mp4Child(bytes, tracks.single, 'mdia');
    final stbl = _mp4Child(bytes, _mp4Child(bytes, mdia, 'minf'), 'stbl');
    final stsd = _mp4Child(bytes, stbl, 'stsd');
    _Mp4Fields(bytes, stsd).require(_mp4AudioEntryEnd);
    return _Mp4AudioTrack(
      bytes: bytes,
      ftyp: ftyp,
      moov: moov,
      stsd: stsd,
      mediaTimescale: _Mp4TimeHeader.of(
        bytes,
        _mp4Child(bytes, mdia, 'mdhd'),
      ).timescale,
      movieTimescale: _Mp4TimeHeader.of(
        bytes,
        _mp4Child(bytes, moov, 'mvhd'),
      ).timescale,
      samples: _mp4Samples(bytes, stbl),
    );
  }

  /// The sample entry's format, channel count and sample rate. The rest of
  /// it differs between files of one format, such as the measured bit rate.
  List<int> get audioFormat {
    final entry = stsd.contentStart + 8;
    return [
      ...bytes.sublist(entry + 4, entry + 8),
      ...bytes.sublist(entry + 24, entry + 26),
      ...bytes.sublist(entry + 32, entry + 36),
    ];
  }

  int get mediaDuration =>
      samples.fold(0, (total, sample) => total + sample.duration);

  Duration get duration =>
      Duration(microseconds: mediaDuration * 1000000 ~/ mediaTimescale);
}

/// Where mvhd and mdhd keep their timescale and duration.
class _Mp4TimeHeader {
  final int timescaleOffset;
  final int durationOffset;
  final bool isLong;
  final int timescale;

  const _Mp4TimeHeader(
    this.timescaleOffset,
    this.durationOffset,
    this.isLong,
    this.timescale,
  );

  factory _Mp4TimeHeader.of(Uint8List bytes, _Mp4Box box) {
    final fields = _Mp4Fields(bytes, box);
    final isLong = fields.uint8(0) == 1;
    final timescaleOffset = isLong ? 20 : 12;
    final durationOffset = isLong ? 24 : 16;
    final timescale = fields.uint32(timescaleOffset);
    if (timescale == 0) {
      throw const VoiceRecordingMergeException('MP4 timescale missing');
    }
    fields.require(durationOffset + (isLong ? 8 : 4));
    return _Mp4TimeHeader(timescaleOffset, durationOffset, isLong, timescale);
  }
}

List<_Mp4Sample> _mp4Samples(Uint8List bytes, _Mp4Box stbl) {
  final stsz = _Mp4Fields(bytes, _mp4Child(bytes, stbl, 'stsz'));
  final fixedSize = stsz.uint32(4);
  final sampleCount = stsz.uint32(8);
  if (sampleCount == 0 ||
      sampleCount > bytes.length ||
      fixedSize > bytes.length ~/ sampleCount) {
    throw const VoiceRecordingMergeException('MP4 sample count out of range');
  }
  if (fixedSize == 0) {
    stsz.requireTable(12, sampleCount, 4);
  }
  int sizeOf(int sample) =>
      fixedSize != 0 ? fixedSize : stsz.uint32(12 + sample * 4);

  final durations = _mp4SampleDurations(bytes, stbl, sampleCount);
  final chunkOffsets = _mp4ChunkOffsets(bytes, stbl);

  final stsc = _Mp4Fields(bytes, _mp4Child(bytes, stbl, 'stsc'));
  final stscEntries = stsc.uint32(4);
  stsc.requireTable(8, stscEntries, 12);
  if (stscEntries == 0) {
    throw const VoiceRecordingMergeException('MP4 sample tables disagree');
  }

  final samples = <_Mp4Sample>[];
  var stscEntry = 0;
  for (var chunk = 0; chunk < chunkOffsets.length; chunk++) {
    while (stscEntry + 1 < stscEntries &&
        stsc.uint32(8 + (stscEntry + 1) * 12) <= chunk + 1) {
      stscEntry++;
    }
    final samplesInChunk = stsc.uint32(8 + stscEntry * 12 + 4);
    var offset = chunkOffsets[chunk];
    for (var i = 0; i < samplesInChunk && samples.length < sampleCount; i++) {
      final size = sizeOf(samples.length);
      if (size > bytes.length - offset) {
        throw const VoiceRecordingMergeException('MP4 sample out of file');
      }
      samples.add(_Mp4Sample(offset, size, durations[samples.length]));
      offset += size;
    }
  }
  if (samples.length != sampleCount) {
    throw const VoiceRecordingMergeException('MP4 sample tables disagree');
  }
  return samples;
}

/// Expands the runs of the stts box, never past [sampleCount], which the
/// caller has held to the size of the file.
List<int> _mp4SampleDurations(Uint8List bytes, _Mp4Box stbl, int sampleCount) {
  final stts = _Mp4Fields(bytes, _mp4Child(bytes, stbl, 'stts'));
  final runs = stts.uint32(4);
  stts.requireTable(8, runs, 8);
  final durations = <int>[];
  for (var run = 0; run < runs; run++) {
    final samples = stts.uint32(8 + run * 8);
    if (samples > sampleCount - durations.length) {
      throw const VoiceRecordingMergeException('MP4 sample tables disagree');
    }
    durations.addAll(List.filled(samples, stts.uint32(12 + run * 8)));
  }
  if (durations.length != sampleCount) {
    throw const VoiceRecordingMergeException('MP4 sample tables disagree');
  }
  return durations;
}

List<int> _mp4ChunkOffsets(Uint8List bytes, _Mp4Box stbl) {
  final stcoBox = _mp4OptionalChild(bytes, stbl, 'stco');
  if (stcoBox != null) {
    final stco = _Mp4Fields(bytes, stcoBox);
    final chunks = stco.uint32(4);
    stco.requireTable(8, chunks, 4);
    return [for (var i = 0; i < chunks; i++) stco.uint32(8 + i * 4)];
  }
  final co64 = _Mp4Fields(bytes, _mp4Child(bytes, stbl, 'co64'));
  final chunks = co64.uint32(4);
  co64.requireTable(8, chunks, 8);
  return [for (var i = 0; i < chunks; i++) co64.uint64(8 + i * 8)];
}

Uint8List _mp4Box(String type, List<Uint8List> content) {
  final size = content.fold(8, (total, part) => total + part.length);
  final builder = BytesBuilder(copy: false)
    ..add(_uint32(size))
    ..add(type.codeUnits);
  content.forEach(builder.add);
  return builder.takeBytes();
}

Uint8List _uint32(int value) {
  final bytes = Uint8List(4);
  ByteData.sublistView(bytes).setUint32(0, value);
  return bytes;
}

Uint8List _uint32s(List<int> values) {
  final builder = BytesBuilder(copy: false);
  values.map(_uint32).forEach(builder.add);
  return builder.takeBytes();
}

/// All samples go into one chunk right behind the moov box, which also lets
/// a player start without seeking to the end of the file first.
Uint8List _mp4SampleTable(
  _Mp4AudioTrack track,
  List<_Mp4Sample> samples,
  int mediaDataOffset,
) {
  final durationRuns = <List<int>>[];
  for (final sample in samples) {
    if (durationRuns.isNotEmpty && durationRuns.last[1] == sample.duration) {
      durationRuns.last[0]++;
    } else {
      durationRuns.add([1, sample.duration]);
    }
  }
  return _mp4Box('stbl', [
    track.bytes.sublist(track.stsd.start, track.stsd.end),
    _mp4Box('stts', [
      _uint32s([0, durationRuns.length, ...durationRuns.expand((run) => run)]),
    ]),
    _mp4Box('stsc', [
      _uint32s([0, 1, 1, samples.length, 1]),
    ]),
    _mp4Box('stsz', [
      _uint32s([0, 0, samples.length, ...samples.map((s) => s.size)]),
    ]),
    _mp4Box('stco', [
      _uint32s([0, 1, mediaDataOffset]),
    ]),
  ]);
}

Uint8List _mp4WithDuration(
  Uint8List bytes,
  _Mp4Box box,
  int durationOffset,
  bool isLong,
  int duration,
) {
  final patched = bytes.sublist(box.start, box.end);
  final offset = box.contentStart - box.start + durationOffset;
  final data = ByteData.sublistView(patched);
  if (isLong) {
    data.setUint64(offset, duration);
  } else {
    data.setUint32(offset, duration);
  }
  return patched;
}

/// The last edit plays on to the new end of the media. The edits before it,
/// usually none, stay as they are. Returns the edit list with the duration of
/// the track it now describes.
(Uint8List, int) _mp4ExtendEdits(
  Uint8List bytes,
  _Mp4Box elst,
  int mediaDuration,
  int mediaTimescale,
  int movieTimescale,
) {
  final fields = _Mp4Fields(bytes, elst);
  final isLong = fields.uint8(0) == 1;
  final entries = fields.uint32(4);
  final entrySize = isLong ? 20 : 12;
  fields.requireTable(8, entries, entrySize);
  if (entries == 0) {
    throw const VoiceRecordingMergeException('empty MP4 edit list');
  }
  final patched = bytes.sublist(elst.start, elst.end);
  final data = ByteData.sublistView(patched);
  final content = elst.contentStart - elst.start;
  var trackDuration = 0;
  for (var i = 0; i < entries; i++) {
    final entry = content + 8 + i * entrySize;
    if (i < entries - 1) {
      trackDuration += isLong ? data.getUint64(entry) : data.getUint32(entry);
      continue;
    }
    final mediaStart = isLong
        ? data.getInt64(entry + 8)
        : data.getInt32(entry + 4);
    final edit =
        (mediaDuration - mediaStart) * movieTimescale ~/ mediaTimescale;
    if (edit < 0) {
      throw const VoiceRecordingMergeException('MP4 edit out of media');
    }
    if (isLong) {
      data.setUint64(entry, edit);
    } else {
      data.setUint32(entry, edit);
    }
    trackDuration += edit;
  }
  return (patched, trackDuration);
}

Uint8List _mp4Moov(
  _Mp4AudioTrack track,
  List<_Mp4Sample> samples,
  int mediaDuration,
  int mediaDataOffset,
) {
  final bytes = track.bytes;
  final movieDuration =
      mediaDuration * track.movieTimescale ~/ track.mediaTimescale;

  final trak = _mp4Child(bytes, track.moov, 'trak');
  final elst = switch (_mp4OptionalChild(bytes, trak, 'edts')) {
    final edts? => _mp4Child(bytes, edts, 'elst'),
    null => null,
  };
  final edits = elst == null
      ? null
      : _mp4ExtendEdits(
          bytes,
          elst,
          mediaDuration,
          track.mediaTimescale,
          track.movieTimescale,
        );
  final trackDuration = edits?.$2 ?? movieDuration;

  Uint8List rebuild(_Mp4Box box) {
    switch (box.type) {
      case 'moov' || 'trak' || 'edts' || 'mdia' || 'minf':
        return _mp4Box(box.type, [
          for (final child in _mp4Boxes(bytes, box.contentStart, box.end))
            rebuild(child),
        ]);
      case 'stbl':
        return _mp4SampleTable(track, samples, mediaDataOffset);
      case 'elst':
        return edits!.$1;
      case 'mvhd':
        final header = _Mp4TimeHeader.of(bytes, box);
        return _mp4WithDuration(
          bytes,
          box,
          header.durationOffset,
          header.isLong,
          trackDuration,
        );
      case 'mdhd':
        final header = _Mp4TimeHeader.of(bytes, box);
        return _mp4WithDuration(
          bytes,
          box,
          header.durationOffset,
          header.isLong,
          mediaDuration,
        );
      case 'tkhd':
        final fields = _Mp4Fields(bytes, box);
        final isLong = fields.uint8(0) == 1;
        final durationOffset = isLong ? 28 : 20;
        fields.require(durationOffset + (isLong ? 8 : 4));
        return _mp4WithDuration(
          bytes,
          box,
          durationOffset,
          isLong,
          trackDuration,
        );
      default:
        return bytes.sublist(box.start, box.end);
    }
  }

  return rebuild(track.moov);
}

Uint8List _joinMp4Audio(Uint8List firstBytes, Uint8List secondBytes) {
  final first = _Mp4AudioTrack.parse(firstBytes);
  final second = _Mp4AudioTrack.parse(secondBytes);
  if (first.mediaTimescale != second.mediaTimescale ||
      !_sameBytes(first.audioFormat, second.audioFormat)) {
    throw const VoiceRecordingMergeException('different MP4 audio formats');
  }

  final samples = [...first.samples, ...second.samples];
  final mediaDuration = first.mediaDuration + second.mediaDuration;
  final ftyp = firstBytes.sublist(first.ftyp.start, first.ftyp.end);

  // The chunk offset does not change the size of the moov box it is in.
  final moovSize = _mp4Moov(first, samples, mediaDuration, 0).length;
  final mediaDataStart = ftyp.length + moovSize + 8;
  final moov = _mp4Moov(first, samples, mediaDuration, mediaDataStart);

  final mediaSize = samples.fold(0, (total, sample) => total + sample.size);
  final output = BytesBuilder(copy: false)
    ..add(ftyp)
    ..add(moov)
    ..add(_uint32(mediaSize + 8))
    ..add('mdat'.codeUnits);
  for (final sample in first.samples) {
    output.add(
      Uint8List.sublistView(
        firstBytes,
        sample.offset,
        sample.offset + sample.size,
      ),
    );
  }
  for (final sample in second.samples) {
    output.add(
      Uint8List.sublistView(
        secondBytes,
        sample.offset,
        sample.offset + sample.size,
      ),
    );
  }
  return output.takeBytes();
}

bool _sameBytes(List<int> a, List<int> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}
