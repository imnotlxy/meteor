import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

/// The clipboard of macOS and Windows, in the Rust crate under `rust/`.
///
/// Called on the isolate's thread, which in the root isolate is the
/// platform thread the clipboard is to be used on; the crate decodes and
/// converts images on threads of its own and answers on a port.
abstract interface class NativeClipboard {
  static ({NativeClipboard? clipboard})? _override;

  /// The clipboard to use instead of the method channel: the crate's on
  /// macOS and Windows, null elsewhere, or what a test chose.
  static NativeClipboard? get active => switch (_override) {
    (:final clipboard) => clipboard,
    null =>
      !kIsWeb && (Platform.isMacOS || Platform.isWindows)
          ? const _CrateClipboard()
          : null,
  };

  /// Makes [active] [clipboard] on every platform, a fake or null for the
  /// method channel, so that no test reaches the real clipboard.
  @visibleForTesting
  static void overrideForTesting(NativeClipboard? clipboard) =>
      _override = (clipboard: clipboard);

  @visibleForTesting
  static void resetForTesting() => _override = null;

  /// What the clipboard holds, as a list whose first item names it:
  /// `[nothing]`, `[files, paths]`, `[image, mimeType, bytes]` or
  /// `[imageError, error]`.
  Future<List<Object?>> paste();

  /// Copies the image in [png], and in [original] for apps that know
  /// [originalMimeType].
  Future<NativeCopy> copy(
    Uint8List png, {
    required Uint8List original,
    required String? originalMimeType,
  });
}

enum NativeCopy {
  done,

  /// Another app held the clipboard, so nothing was copied.
  busy,

  /// The PNG does not decode.
  undecodable,

  failed,
}

class _CrateClipboard implements NativeClipboard {
  const _CrateClipboard();

  @override
  Future<List<Object?>> paste() =>
      _reply((port) => _paste(NativeApi.postCObject.cast(), port));

  @override
  Future<NativeCopy> copy(
    Uint8List png, {
    required Uint8List original,
    required String? originalMimeType,
  }) async {
    final prepared = await _reply(
      (port) => prepareCopyTo(
        port,
        png,
        original: original,
        originalMimeType: originalMimeType,
      ),
    );
    // The crate frees the prepared copy once this list is gone, unless the
    // copy took it over first; passing the list keeps it alive meanwhile.
    if (prepared case [final Uint8List handle]) {
      final address = ByteData.sublistView(handle).getUint64(0, Endian.host);
      return switch (_copy(Pointer.fromAddress(address), handle)) {
        0 => NativeCopy.done,
        1 => NativeCopy.busy,
        _ => NativeCopy.failed,
      };
    }
    return NativeCopy.undecodable;
  }

  static Future<List<Object?>> _reply(void Function(int port) call) async {
    final port = ReceivePort('meteor_files clipboard');
    try {
      call(port.sendPort.nativePort);
      return await port.first as List<Object?>;
    } finally {
      port.close();
    }
  }
}

/// Asks the crate to prepare a copy of [png] and answer on [port]; the
/// arguments are copied before this returns.
@visibleForTesting
void prepareCopyTo(
  int port,
  Uint8List png, {
  required Uint8List original,
  required String? originalMimeType,
}) => using((arena) {
  Pointer<Uint8> copied(Uint8List bytes) =>
      arena<Uint8>(bytes.isEmpty ? 1 : bytes.length)
        ..asTypedList(bytes.length).setAll(0, bytes);
  _prepareCopy(
    copied(png),
    png.length,
    copied(original),
    original.length,
    originalMimeType == null
        ? nullptr
        : originalMimeType.toNativeUtf8(allocator: arena),
    NativeApi.postCObject.cast(),
    port,
  );
});

/// How many prepared copies the crate holds for Dart, how many it handed
/// over, and how many it could not hand over; for tests of who frees them.
@visibleForTesting
({int held, int posted, int unposted}) preparedCopyCounts() => using((arena) {
  final counts = arena<Int64>(3);
  _counts(counts);
  return (held: counts[0], posted: counts[1], unposted: counts[2]);
});

const _asset = 'package:meteor_files/clipboard';

@Native<Void Function(Pointer<Void>, Int64)>(
  symbol: 'meteor_files_clipboard_paste',
  assetId: _asset,
)
external void _paste(Pointer<Void> post, int port);

@Native<
  Void Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Utf8>,
    Pointer<Void>,
    Int64,
  )
>(symbol: 'meteor_files_clipboard_prepare_copy', assetId: _asset)
external void _prepareCopy(
  Pointer<Uint8> png,
  int pngLength,
  Pointer<Uint8> original,
  int originalLength,
  Pointer<Utf8> originalMimeType,
  Pointer<Void> post,
  int port,
);

@Native<Int32 Function(Pointer<Void>, Handle)>(
  symbol: 'meteor_files_clipboard_copy',
  assetId: _asset,
)
external int _copy(Pointer<Void> prepared, Object handle);

@Native<Void Function(Pointer<Int64>)>(
  symbol: 'meteor_files_clipboard_prepared_counts',
  assetId: _asset,
)
external void _counts(Pointer<Int64> counts);
