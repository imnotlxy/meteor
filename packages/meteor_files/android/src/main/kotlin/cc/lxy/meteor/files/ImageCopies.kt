package cc.lxy.meteor.files

import java.io.IOException
import java.util.ArrayDeque
import java.util.concurrent.Executor

/**
 * Puts copied images on the clipboard one after another: a copy is stored on
 * [files], published on [main] and cleaned up after on [files] before the
 * next one starts. Overlapping copies would otherwise let the cleanup of an
 * earlier one delete the file of a later one the clipboard already offers.
 *
 * Its state is only touched on [main]; what the work on [files] keeps is
 * decided there and handed over as it is.
 */
internal class ImageCopies(
    private val images: CopiedImages,
    private val files: Executor,
    private val main: Executor,
    private val publish: (name: String, mimeType: String) -> Boolean,
) {
    private class Request(val bytes: ByteArray, val mimeType: String, val done: (Boolean) -> Unit)

    private val waiting = ArrayDeque<Request>()

    /** The image being copied, which the clipboard may not name yet. */
    private var copying: String? = null

    /** Copies [bytes]; [done] tells on [main] whether the clipboard took them. */
    fun copy(bytes: ByteArray, mimeType: String, done: (Boolean) -> Unit) {
        waiting.add(Request(bytes, mimeType, done))
        if (copying == null) startNext()
    }

    /** Deletes the images but [described], the one the clipboard names, and the one being copied. */
    fun sweep(described: String?) {
        val kept = setOfNotNull(described, copying)
        files.execute { images.keepOnly(kept) }
    }

    private fun startNext() {
        val request = waiting.poll() ?: return
        val name = images.newName(request.mimeType)
        copying = name
        files.execute {
            val stored = try {
                images.store(name, request.bytes)
                true
            } catch (error: IOException) {
                false
            }
            main.execute { finish(name, request, stored) }
        }
    }

    private fun finish(name: String, request: Request, stored: Boolean) {
        val published = stored && publish(name, request.mimeType)
        request.done(published)
        files.execute {
            if (published) images.keepOnly(setOf(name)) else images.fileNamed(name)?.delete()
            main.execute {
                copying = null
                startNext()
            }
        }
    }
}
