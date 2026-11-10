package cc.lxy.meteor.media

import java.nio.ByteBuffer
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService

/**
 * What an open camera holds for as long as CameraX may still use it, past
 * the session's own close: the decoder, until the last frame offered to it
 * returned, and the preview texture, until every surface lent from it came
 * back. Each is released once.
 *
 * [frame] is called on [analysisThread], which runs one task at a time;
 * everything else on [main].
 */
internal class ScanHoldings(
    decoder: Long,
    private val frames: QrFrameDecoder,
    private val analysisThread: ExecutorService,
    private val main: Executor,
    private val onFirstFrame: () -> Unit,
    private val releaseTexture: () -> Unit,
) {
    /** Zero once released. Only the analysis thread reads and clears it. */
    private var decoderOfAnalysis = decoder
    private var sawFrame = false

    private var surfacesLent = 0
    private var isClosed = false

    /** A frame arrived, with the part of [plane] to read unless it has none. */
    fun frame(plane: ByteBuffer, window: LumaWindow?) {
        if (decoderOfAnalysis == 0L) {
            return
        }
        if (window != null) {
            frames.offer(decoderOfAnalysis, plane, window.offset, window.width, window.height, window.stride)
        }
        if (!sawFrame) {
            sawFrame = true
            main.execute(onFirstFrame)
        }
    }

    fun surfaceLent() {
        surfacesLent++
    }

    /** CameraX may write to a surface until it reports being done with it. */
    fun surfaceReturned() {
        surfacesLent--
        releaseTextureOnceUnused()
    }

    fun close() {
        if (isClosed) {
            return
        }
        isClosed = true
        // Behind whatever frame the thread still reads, and ahead of any
        // CameraX hands it late.
        analysisThread.execute {
            frames.release(decoderOfAnalysis)
            decoderOfAnalysis = 0
        }
        analysisThread.shutdown()
        releaseTextureOnceUnused()
    }

    private fun releaseTextureOnceUnused() {
        if (isClosed && surfacesLent == 0) {
            releaseTexture()
        }
    }
}
