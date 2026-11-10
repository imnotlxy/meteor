package cc.lxy.meteor.media

import java.nio.ByteBuffer

/** A QR decoder as a camera reaches it, by a handle retained for it. */
internal interface QrFrameDecoder {
    /**
     * Offers the luma plane in the direct buffer [plane], which the decoder
     * copies only when it is free to read it. Never waits.
     */
    fun offer(decoder: Long, plane: ByteBuffer, offset: Int, width: Int, height: Int, stride: Int): Boolean

    fun release(decoder: Long)
}

/**
 * The hub's decoder, by a handle Dart retained for it. Both functions are
 * the hub's own (`native/hub/src/ffi/android.rs`), whose library the app
 * loads before any plugin runs.
 */
internal object QrFrames : QrFrameDecoder {
    external override fun offer(
        decoder: Long,
        plane: ByteBuffer,
        offset: Int,
        width: Int,
        height: Int,
        stride: Int,
    ): Boolean

    external override fun release(decoder: Long)
}
