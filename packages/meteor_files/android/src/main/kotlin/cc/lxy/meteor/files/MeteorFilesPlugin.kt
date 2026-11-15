package cc.lxy.meteor.files

import android.app.Activity
import android.content.Intent
import java.io.File
import java.io.FileInputStream
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * Saves a downloaded file where the user picks, through the system's
 * document creator, for the `cc.lxy.meteor/file_exporter` channel, and
 * copies images to and pastes attachments from the clipboard, through
 * [ImageClipboard] and [AttachmentClipboard]. Sign-in pages open through
 * [BrowserSignIn].
 */
class MeteorFilesPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler,
    PluginRegistry.ActivityResultListener {
    private companion object {
        const val FILE_EXPORT_REQUEST_CODE = 0x4d45
    }

    private var channel: MethodChannel? = null
    private var imageClipboardChannel: MethodChannel? = null
    private var attachmentClipboardChannel: MethodChannel? = null
    private var imageClipboard: ImageClipboard? = null
    private var browserSignInChannel: MethodChannel? = null
    private val browserSignIn = BrowserSignIn()
    private var activityBinding: ActivityPluginBinding? = null
    private var pendingFileExportResult: MethodChannel.Result? = null
    private var pendingFileExportSource: String? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/file_exporter").also {
            it.setMethodCallHandler(this)
        }
        val messenger = binding.binaryMessenger
        val context = binding.applicationContext
        val images = ImageClipboard(context)
        imageClipboard = images
        imageClipboardChannel = MethodChannel(messenger, "cc.lxy.meteor/image_clipboard").also {
            it.setMethodCallHandler(images)
        }
        attachmentClipboardChannel = MethodChannel(messenger, "cc.lxy.meteor/attachment_transfer").also {
            it.setMethodCallHandler(AttachmentClipboard(context))
        }
        browserSignIn.scheme = signInScheme(context)
        browserSignInChannel = MethodChannel(messenger, "cc.lxy.meteor/browser_sign_in").also {
            it.setMethodCallHandler(browserSignIn)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        abandonPendingFileExport()
        browserSignIn.abandon()
        browserSignInChannel?.setMethodCallHandler(null)
        browserSignInChannel = null
        channel?.setMethodCallHandler(null)
        channel = null
        imageClipboardChannel?.setMethodCallHandler(null)
        imageClipboardChannel = null
        attachmentClipboardChannel?.setMethodCallHandler(null)
        attachmentClipboardChannel = null
        imageClipboard?.detach()
        imageClipboard = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activityBinding = binding
        binding.addActivityResultListener(this)
        browserSignIn.attach(binding.activity)
        imageClipboard?.attach(binding.activity)
    }

    // The save dialog's result is delivered to the recreated activity, so a
    // pending export survives a configuration change.
    override fun onDetachedFromActivityForConfigChanges() {
        releaseActivity()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        onAttachedToActivity(binding)
    }

    // Without an activity the save dialog's result never arrives, and Dart
    // would wait for it forever while later exports queue behind it.
    override fun onDetachedFromActivity() {
        releaseActivity()
        abandonPendingFileExport()
        browserSignIn.abandon()
    }

    private fun releaseActivity() {
        activityBinding?.removeActivityResultListener(this)
        browserSignIn.detach()
        activityBinding = null
        imageClipboard?.detach()
    }

    private fun abandonPendingFileExport() {
        val result = pendingFileExportResult ?: return
        pendingFileExportResult = null
        pendingFileExportSource = null
        result.error("export_failed", "The app closed before the file was saved", null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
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

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != FILE_EXPORT_REQUEST_CODE) {
            return browserSignIn.onActivityResult(requestCode, resultCode, data)
        }
        completeFileExport(resultCode, data)
        return true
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
        val activity = activityBinding?.activity
        if (activity == null) {
            result.error("export_failed", "Could not open the save dialog", null)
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
            activity.startActivityForResult(intent, FILE_EXPORT_REQUEST_CODE)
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
        val activity = activityBinding?.activity
        if (resultCode != Activity.RESULT_OK || destination == null || sourcePath == null ||
            activity == null
        ) {
            result.success(false)
            return
        }

        val contentResolver = activity.contentResolver
        Thread {
            try {
                FileInputStream(sourcePath).use { input ->
                    contentResolver.openOutputStream(destination, "w")?.use { output ->
                        input.copyTo(output)
                    } ?: throw IllegalStateException("Could not open the selected save location")
                }
                activity.runOnUiThread { result.success(true) }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    result.error("export_failed", error.message ?: "Could not save file", null)
                }
            }
        }.start()
    }
}
