package cc.lxy.meteor

import android.app.Activity
import android.content.ContentValues
import android.content.Intent
import android.os.Build
import android.provider.MediaStore
import java.io.File
import java.io.FileInputStream
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private companion object {
        const val FILE_EXPORT_REQUEST_CODE = 0x4d45
    }

    private var pendingFileExportResult: MethodChannel.Result? = null
    private var pendingFileExportSource: String? = null

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == FILE_EXPORT_REQUEST_CODE) {
            completeFileExport(resultCode, data)
        } else {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "meteor/file_exporter"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "exportFile" -> {
                    val arguments = call.arguments as? Map<*, *>
                    val sourcePath = arguments?.get("sourcePath") as? String
                    val fileName = arguments?.get("fileName") as? String
                    val mimeType = arguments?.get("mimeType") as? String
                    if (sourcePath == null || fileName == null || mimeType == null) {
                        result.error("invalid_file", "Expected a source path, file name, and MIME type", null)
                    } else {
                        exportFile(sourcePath, fileName, mimeType, result)
                    }
                }
                else -> result.notImplemented()
            }
        }

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "meteor/video_metadata"
        ).setMethodCallHandler(VideoMetadataReader())

        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "meteor/image_saver"
        ).setMethodCallHandler { call, result ->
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
    }

    private fun exportFile(
        sourcePath: String,
        fileName: String,
        mimeType: String,
        result: MethodChannel.Result
    ) {
        if (pendingFileExportResult != null) {
            result.error("export_in_progress", "Another file is already being saved", null)
            return
        }
        if (!File(sourcePath).isFile) {
            result.error("missing_file", "The downloaded file is unavailable", null)
            return
        }

        pendingFileExportResult = result
        pendingFileExportSource = sourcePath
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mimeType.ifBlank { "application/octet-stream" }
            putExtra(Intent.EXTRA_TITLE, fileName)
        }
        try {
            startActivityForResult(intent, FILE_EXPORT_REQUEST_CODE)
        } catch (error: Exception) {
            pendingFileExportResult = null
            pendingFileExportSource = null
            result.error("export_failed", error.message ?: "Could not open the save dialog", null)
        }
    }

    private fun completeFileExport(resultCode: Int, data: Intent?) {
        val result = pendingFileExportResult ?: return
        val sourcePath = pendingFileExportSource
        pendingFileExportResult = null
        pendingFileExportSource = null
        val destination = data?.data
        if (resultCode != Activity.RESULT_OK || destination == null || sourcePath == null) {
            result.success(false)
            return
        }

        Thread {
            try {
                FileInputStream(sourcePath).use { input ->
                    contentResolver.openOutputStream(destination, "w")?.use { output ->
                        input.copyTo(output)
                    } ?: throw IllegalStateException("Could not open the selected save location")
                }
                runOnUiThread { result.success(true) }
            } catch (error: Exception) {
                runOnUiThread {
                    result.error("export_failed", error.message ?: "Could not save file", null)
                }
            }
        }.start()
    }

    private fun savePngToGallery(bytes: ByteArray, result: MethodChannel.Result) {
        Thread {
            try {
                writePngToGallery(bytes)
                runOnUiThread { result.success(true) }
            } catch (error: Exception) {
                runOnUiThread {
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

        val resolver = contentResolver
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
