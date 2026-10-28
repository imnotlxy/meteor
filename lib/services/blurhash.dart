/// BlurHash (https://blurha.sh, MSC2448) decoding for image placeholders.
///
/// Decoding is pure Dart; [BlurhashImageCache] turns hashes into small
/// `ui.Image`s once and shares them between every bubble showing the same
/// hash, so rebuilding a placeholder never re-runs the decoder.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

const String _base83Alphabet =
    '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#\$%*+,-.:;=?@[]^_{|}~';

final Map<int, int> _base83ValueByCodeUnit = {
  for (var index = 0; index < _base83Alphabet.length; index++)
    _base83Alphabet.codeUnitAt(index): index,
};

int? _decodeBase83(String hash, int start, int end) {
  var value = 0;
  for (var index = start; index < end; index++) {
    final digit = _base83ValueByCodeUnit[hash.codeUnitAt(index)];
    if (digit == null) {
      return null;
    }
    value = value * 83 + digit;
  }
  return value;
}

/// Checks the structure without decoding: every character is base83 and the
/// length matches the component counts encoded in the first character.
bool isValidBlurhash(String hash) {
  if (hash.length < 6 || _decodeBase83(hash, 0, hash.length) == null) {
    return false;
  }
  final sizeFlag = _decodeBase83(hash, 0, 1)!;
  final componentsX = sizeFlag % 9 + 1;
  final componentsY = sizeFlag ~/ 9 + 1;
  return componentsY <= 9 && hash.length == 4 + 2 * componentsX * componentsY;
}

double _srgbToLinear(int value) {
  final normalized = value / 255;
  return normalized <= 0.04045
      ? normalized / 12.92
      : math.pow((normalized + 0.055) / 1.055, 2.4).toDouble();
}

int _linearToSrgb(double value) {
  final clamped = value.clamp(0.0, 1.0);
  final encoded = clamped <= 0.0031308
      ? clamped * 12.92
      : 1.055 * math.pow(clamped, 1 / 2.4) - 0.055;
  return (encoded * 255 + 0.5).floor().clamp(0, 255);
}

double _signedSquare(double value) =>
    value < 0 ? -value * value : value * value;

/// Decodes [hash] into `width * height` RGBA pixels, or `null` if the hash is
/// malformed. [punch] scales the contrast of the colour components.
Uint8List? decodeBlurhash(
  String hash,
  int width,
  int height, {
  double punch = 1,
}) {
  if (width <= 0 || height <= 0 || !isValidBlurhash(hash)) {
    return null;
  }

  final sizeFlag = _decodeBase83(hash, 0, 1)!;
  final componentsX = sizeFlag % 9 + 1;
  final componentsY = sizeFlag ~/ 9 + 1;
  final maximumValue = (_decodeBase83(hash, 1, 2)! + 1) / 166 * punch;

  final colors = List<List<double>>.generate(componentsX * componentsY, (
    index,
  ) {
    if (index == 0) {
      final value = _decodeBase83(hash, 2, 6)!;
      return [
        _srgbToLinear(value >> 16),
        _srgbToLinear((value >> 8) & 255),
        _srgbToLinear(value & 255),
      ];
    }
    final value = _decodeBase83(hash, 4 + index * 2, 6 + index * 2)!;
    return [
      _signedSquare((value ~/ (19 * 19) - 9) / 9) * maximumValue,
      _signedSquare((value ~/ 19 % 19 - 9) / 9) * maximumValue,
      _signedSquare((value % 19 - 9) / 9) * maximumValue,
    ];
  });

  final cosX = Float64List(width * componentsX);
  for (var x = 0; x < width; x++) {
    for (var i = 0; i < componentsX; i++) {
      cosX[x * componentsX + i] = math.cos(math.pi * x * i / width);
    }
  }
  final cosY = Float64List(height * componentsY);
  for (var y = 0; y < height; y++) {
    for (var j = 0; j < componentsY; j++) {
      cosY[y * componentsY + j] = math.cos(math.pi * y * j / height);
    }
  }

  final pixels = Uint8List(width * height * 4);
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      var red = 0.0;
      var green = 0.0;
      var blue = 0.0;
      for (var j = 0; j < componentsY; j++) {
        for (var i = 0; i < componentsX; i++) {
          final basis = cosX[x * componentsX + i] * cosY[y * componentsY + j];
          final color = colors[i + j * componentsX];
          red += color[0] * basis;
          green += color[1] * basis;
          blue += color[2] * basis;
        }
      }
      final offset = (y * width + x) * 4;
      pixels[offset] = _linearToSrgb(red);
      pixels[offset + 1] = _linearToSrgb(green);
      pixels[offset + 2] = _linearToSrgb(blue);
      pixels[offset + 3] = 255;
    }
  }
  return pixels;
}

/// A small LRU cache of decoded placeholder images keyed by hash.
///
/// Evicted images are not disposed: a placeholder that is still on screen may
/// hold one, and at 32×32 pixels the garbage collector reclaiming them is
/// cheap enough.
class BlurhashImageCache {
  static const int decodedSize = 32;
  static final BlurhashImageCache instance = BlurhashImageCache(capacity: 128);

  final int capacity;
  final Future<ui.Image> Function(String hash) _decode;
  final LinkedHashMap<String, _BlurhashCacheEntry> _entries =
      LinkedHashMap<String, _BlurhashCacheEntry>();

  BlurhashImageCache({
    required this.capacity,
    Future<ui.Image> Function(String hash)? decode,
  }) : _decode = decode ?? _decodeToImage;

  int get length => _entries.length;

  bool contains(String hash) => _entries.containsKey(hash);

  /// The already decoded image, so a remounted placeholder can paint it in
  /// its first frame instead of flashing the fallback.
  ui.Image? decodedImageFor(String hash) => _touch(hash)?.image;

  /// Resolves to `null` for malformed hashes so callers fall back to their
  /// default placeholder.
  Future<ui.Image?> imageFor(String hash) {
    final cached = _touch(hash);
    if (cached != null) {
      return cached.future;
    }

    final entry = _BlurhashCacheEntry();
    entry.future = isValidBlurhash(hash)
        ? _decode(hash).then<ui.Image?>((image) {
            entry.image = image;
            return image;
          }, onError: (_) => null)
        : Future<ui.Image?>.value();
    _entries[hash] = entry;
    while (_entries.length > capacity) {
      _entries.remove(_entries.keys.first);
    }
    return entry.future;
  }

  _BlurhashCacheEntry? _touch(String hash) {
    final entry = _entries.remove(hash);
    if (entry != null) {
      _entries[hash] = entry;
    }
    return entry;
  }

  static Future<ui.Image> _decodeToImage(String hash) async {
    // Yield first so the decoder never runs inside the build that asked for
    // the placeholder.
    await Future<void>.delayed(Duration.zero);
    final pixels = decodeBlurhash(hash, decodedSize, decodedSize);
    if (pixels == null) {
      throw FormatException('Invalid blurhash', hash);
    }
    final completer = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      pixels,
      decodedSize,
      decodedSize,
      ui.PixelFormat.rgba8888,
      completer.complete,
    );
    return completer.future;
  }
}

class _BlurhashCacheEntry {
  late final Future<ui.Image?> future;
  ui.Image? image;
}
