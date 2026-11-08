// The frame encryption keys of a MatrixRTC call, in the shape Element Call
// and the MatrixRTC LiveKit mapping (MSC4195) expect them.
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart' as webrtc;
import 'package:livekit_client/livekit_client.dart';

/// Media keys carry an index from 0 to 255, so the ring holds all of them.
const matrixRtcKeyRingSize = 256;

/// What Element Call's `MatrixKeyProvider` uses, so that both ends try the
/// same number of ratchet steps on a frame they cannot decrypt.
const matrixRtcRatchetWindowSize = 10;

const matrixRtcRatchetSalt = 'LKFrameEncryptionKey';

/// How many frames of a participant may fail to decrypt before its key is
/// taken for a wrong one: the cryptor then reports it, and tries no frame of
/// it until a key for it is set. What livekit-client, and so Element Call,
/// uses.
const matrixRtcFailureTolerance = 10;

/// A key provider for per-participant MatrixRTC media keys: HKDF derivation,
/// a ring of 256 keys per participant, and Element Call's ratchet window.
///
/// `BaseKeyProvider.create` cannot choose the derivation and always derives
/// with PBKDF2, which nobody in a MatrixRTC call can decrypt. So the native
/// provider is built here and wrapped.
///
/// The caller owns the native provider: livekit_client disposes the cryptors
/// it made with it, never the provider, so `keyProvider.dispose()` it once the
/// room using it is disposed.
Future<BaseKeyProvider> createMatrixRtcKeyProvider() async {
  final options = webrtc.KeyProviderOptions(
    sharedKey: false,
    ratchetSalt: Uint8List.fromList(utf8.encode(matrixRtcRatchetSalt)),
    ratchetWindowSize: matrixRtcRatchetWindowSize,
    // The SFU's own blank frames carry these bytes. WebRTC lets such a frame
    // through undecrypted only if it is one of those blank frames.
    uncryptedMagicBytes: Uint8List.fromList(utf8.encode(defaultMagicBytes)),
    failureTolerance: matrixRtcFailureTolerance,
    keyRingSize: matrixRtcKeyRingSize,
    discardFrameWhenCryptorNotReady: true,
    keyDerivationAlgorithm: webrtc.KeyDerivationAlgorithm.kHKDF,
  );
  final native = await webrtc.frameCryptorFactory.createDefaultKeyProvider(
    options,
  );
  return BaseKeyProvider(native, options);
}
