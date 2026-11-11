package cc.lxy.meteor.files

import android.app.Activity
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Handler
import android.os.Looper
import android.os.PersistableBundle
import android.view.ViewTreeObserver
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/** File work of the clipboard, one at a time and in order, for the whole process. */
internal object ClipboardWork {
    val files: ExecutorService = Executors.newSingleThreadExecutor()
}

/**
 * Copies images for the `cc.lxy.meteor/image_clipboard` channel, as a
 * content URI of [ClipboardImageProvider], since the clipboard of Android
 * only carries text, URIs and intents.
 *
 * A decrypted image so lies in the cache as a file, and must stay readable
 * for as long as the clipboard offers it to other apps. Its clip carries the
 * file's name in [EXTRA_COPIED_IMAGE], and the files of all other clips are
 * deleted whenever Meteor can tell what the clipboard holds: right after the
 * next copy, when the clipboard changes while Meteor is in front, and when
 * its window gains focus, which includes the start of the app. Only a window
 * with focus may read the clipboard, so a sweep without focus would see no
 * clip and delete an image still offered.
 */
internal class ImageClipboard(private val context: Context) : MethodChannel.MethodCallHandler {
    private val clipboard = context.getSystemService(ClipboardManager::class.java)
    private val images = CopiedImages(CopiedImages.directoryIn(context.cacheDir))
    private val mainThread = Handler(Looper.getMainLooper())
    private var activity: Activity? = null

    /** The image being copied, which no clip names yet. */
    private var pendingName: String? = null

    private val onFocusChange = ViewTreeObserver.OnWindowFocusChangeListener { hasFocus ->
        if (hasFocus) sweep()
    }
    private val onClipChange = ClipboardManager.OnPrimaryClipChangedListener { sweep() }
    private var focusObserver: ViewTreeObserver? = null

    fun attach(activity: Activity) {
        detach()
        this.activity = activity
        focusObserver = activity.window?.decorView?.viewTreeObserver?.also {
            it.addOnWindowFocusChangeListener(onFocusChange)
        }
        clipboard?.addPrimaryClipChangedListener(onClipChange)
        sweep()
    }

    fun detach() {
        focusObserver?.takeIf { it.isAlive }?.removeOnWindowFocusChangeListener(onFocusChange)
        focusObserver = null
        clipboard?.removePrimaryClipChangedListener(onClipChange)
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "write") {
            result.notImplemented()
            return
        }
        val png = call.argument<ByteArray>("png")
        if (png == null || png.isEmpty()) {
            result.error("unavailable", "Expected a PNG", null)
            return
        }
        val (bytes, mimeType) = CopiedImages.contentOf(
            png,
            call.argument<ByteArray>("original"),
            call.argument<String>("originalMimeType"),
        )
        copy(bytes, mimeType, result)
    }

    private fun copy(bytes: ByteArray, mimeType: String, result: MethodChannel.Result) {
        val name = images.newName(mimeType)
        pendingName = name
        ClipboardWork.files.execute {
            val stored = try {
                images.store(name, bytes)
                true
            } catch (error: IOException) {
                false
            }
            mainThread.post { publish(name, mimeType, stored, result) }
        }
    }

    private fun publish(name: String, mimeType: String, stored: Boolean, result: MethodChannel.Result) {
        if (pendingName == name) pendingName = null
        val published = stored && clipboard != null && try {
            clipboard.setPrimaryClip(clipOf(name, mimeType))
            true
        } catch (error: RuntimeException) {
            // The system refuses clips it cannot hold, e.g. when its binder
            // transaction fails.
            false
        }
        if (published) {
            ClipboardWork.files.execute { images.keepOnly(setOfNotNull(name, pendingName)) }
            result.success(null)
        } else {
            ClipboardWork.files.execute { images.fileNamed(name)?.delete() }
            result.error("unavailable", "The clipboard did not take the image", null)
        }
    }

    // Not marked sensitive: the user copies a picture they are looking at,
    // and the system's preview is how they see it was copied.
    private fun clipOf(name: String, mimeType: String): ClipData {
        val description = ClipDescription(LABEL, arrayOf(mimeType)).apply {
            extras = PersistableBundle().apply { putString(EXTRA_COPIED_IMAGE, name) }
        }
        return ClipData(description, ClipData.Item(ClipboardImageProvider.uriOf(context, name)))
    }

    private fun sweep() {
        val activity = activity ?: return
        if (!activity.hasWindowFocus()) return
        val described = try {
            clipboard?.primaryClipDescription?.extras?.getString(EXTRA_COPIED_IMAGE)
        } catch (error: RuntimeException) {
            return
        }
        val kept = setOfNotNull(described, pendingName)
        ClipboardWork.files.execute { images.keepOnly(kept) }
    }

    companion object {
        private const val LABEL = "Image"
        const val EXTRA_COPIED_IMAGE = "cc.lxy.meteor.files.COPIED_IMAGE"
    }
}
