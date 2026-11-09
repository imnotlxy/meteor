package cc.lxy.meteor.media

import android.content.ContentResolver
import android.content.ContentValues
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Saves edited PNG images to MediaStore's Pictures/Meteor, off the main
 * thread, for the `cc.lxy.meteor/image_saver` channel.
 */
class ImageSaver(private val resolver: ContentResolver) : MethodChannel.MethodCallHandler {
    private val mainHandler = Handler(Looper.getMainLooper())

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "savePngToGallery" -> {
                val bytes = call.arguments as? ByteArray
                if (bytes == null) {
                    result.error("invalid_image", "Expected PNG bytes", null)
                } else {
                    savePngToGallery(bytes, result)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun savePngToGallery(bytes: ByteArray, result: MethodChannel.Result) {
        Thread {
            try {
                writePngToGallery(bytes)
                mainHandler.post { result.success(true) }
            } catch (error: Exception) {
                mainHandler.post {
                    result.error("save_failed", error.message ?: "Could not save image", null)
                }
            }
        }.start()
    }

    private fun writePngToGallery(bytes: ByteArray) {
        val fileName = "meteor_edited_${System.currentTimeMillis()}.png"
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, fileName)
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                put(MediaStore.Images.Media.RELATIVE_PATH, "Pictures/Meteor")
                put(MediaStore.Images.Media.IS_PENDING, 1)
            }
        }

        val uri = resolver.insert(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, values)
            ?: throw IllegalStateException("Could not create gallery item")

        try {
            resolver.openOutputStream(uri)?.use { output ->
                output.write(bytes)
            } ?: throw IllegalStateException("Could not open gallery item")

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                values.clear()
                values.put(MediaStore.Images.Media.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
            }
        } catch (error: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw error
        }
    }
}
