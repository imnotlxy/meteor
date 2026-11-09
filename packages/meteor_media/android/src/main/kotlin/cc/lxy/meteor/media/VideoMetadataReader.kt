package cc.lxy.meteor.media

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executors
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Reads a video's displayed size, length and a JPEG still frame for sending,
 * off the main thread, for the `cc.lxy.meteor/video_metadata` channel.
 */
class VideoMetadataReader : MethodChannel.MethodCallHandler {
    private companion object {
        const val STILL_FRAME_TIME_US = 1_000_000L
        const val MAX_THUMBNAIL_EDGE = 800
        const val JPEG_QUALITY = 80
    }

    private val executor = Executors.newSingleThreadExecutor()
    private val mainHandler = Handler(Looper.getMainLooper())

    /** Lets reads already asked for finish, then ends the reading thread. */
    fun close() {
        executor.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "readVideo") {
            result.notImplemented()
            return
        }
        val path = call.argument<String>("path")
        val thumbnailPath = call.argument<String>("thumbnailPath")
        if (path == null || thumbnailPath == null) {
            result.error("invalid_video", "Expected a video path and a thumbnail path", null)
            return
        }
        executor.execute {
            val metadata = try {
                read(path, thumbnailPath)
            } catch (error: Exception) {
                null
            }
            mainHandler.post { result.success(metadata) }
        }
    }

    private fun read(path: String, thumbnailPath: String): Map<String, Any>? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            val storedWidth = retriever.intMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_WIDTH)
            val storedHeight = retriever.intMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_HEIGHT)
            if (storedWidth == null || storedHeight == null || storedWidth <= 0 || storedHeight <= 0) {
                return null
            }
            val rotation = retriever.intMetadata(MediaMetadataRetriever.METADATA_KEY_VIDEO_ROTATION) ?: 0
            val quarterTurned = rotation % 180 != 0
            val width = if (quarterTurned) storedHeight else storedWidth
            val height = if (quarterTurned) storedWidth else storedHeight
            val durationMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                ?.toLongOrNull() ?: 0L

            val metadata = mutableMapOf<String, Any>(
                "width" to width,
                "height" to height,
                "durationMs" to durationMs,
            )
            val stillTimeUs = if (durationMs * 1000 > STILL_FRAME_TIME_US) STILL_FRAME_TIME_US else 0L
            val frame = retriever.getFrameAtTime(stillTimeUs, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            if (frame != null) {
                val thumbnail = scaledDown(frame)
                File(thumbnailPath).outputStream().use { output ->
                    thumbnail.compress(Bitmap.CompressFormat.JPEG, JPEG_QUALITY, output)
                }
                metadata["thumbnailWidth"] = thumbnail.width
                metadata["thumbnailHeight"] = thumbnail.height
                if (thumbnail !== frame) {
                    thumbnail.recycle()
                }
                frame.recycle()
            }
            return metadata
        } finally {
            retriever.release()
        }
    }

    private fun MediaMetadataRetriever.intMetadata(key: Int): Int? =
        extractMetadata(key)?.toIntOrNull()

    private fun scaledDown(frame: Bitmap): Bitmap {
        val longestEdge = max(frame.width, frame.height)
        if (longestEdge <= MAX_THUMBNAIL_EDGE) {
            return frame
        }
        val scale = MAX_THUMBNAIL_EDGE.toFloat() / longestEdge
        return Bitmap.createScaledBitmap(
            frame,
            (frame.width * scale).roundToInt().coerceAtLeast(1),
            (frame.height * scale).roundToInt().coerceAtLeast(1),
            true,
        )
    }
}
