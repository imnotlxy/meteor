package cc.lxy.meteor.files

import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.ContentResolver
import android.content.Context
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException

/**
 * Reads files and images off the clipboard for the
 * `cc.lxy.meteor/attachment_transfer` channel. On Android they are content
 * URIs, readable only while the clipboard's grant holds, so a paste copies
 * them into [PastedFiles] and answers with the copies, which Dart deletes
 * when it is done with them.
 */
internal class AttachmentClipboard(private val context: Context) : MethodChannel.MethodCallHandler {
    private val clipboard = context.getSystemService(ClipboardManager::class.java)
    private val pasted = PastedFiles(PastedFiles.rootIn(context.cacheDir))
    private val mainThread = Handler(Looper.getMainLooper())

    private val ownAuthorities: Set<String> by lazy(::readOwnAuthorities)

    init {
        clearEarlierPastes(pasted)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "read" -> read(result)
            "mayHoldAttachment" -> result.success(mayHoldAttachment())
            else -> result.notImplemented()
        }
    }

    /**
     * Tells from the clip's description alone, which, unlike reading the
     * clip, the system does not announce to the user.
     */
    private fun mayHoldAttachment(): Boolean {
        val description = try {
            clipboard?.primaryClipDescription
        } catch (error: RuntimeException) {
            null
        } ?: return false
        return (0 until description.mimeTypeCount).any { description.getMimeType(it) !in TEXT_TYPES }
    }

    private fun read(result: MethodChannel.Result) {
        val clip = try {
            clipboard?.primaryClip
        } catch (error: RuntimeException) {
            null
        }
        val uris = clip?.let { (0 until it.itemCount).mapNotNull { index -> it.getItemAt(index).uri } }
            .orEmpty()
            .filter { it.scheme == ContentResolver.SCHEME_CONTENT }
        if (uris.isEmpty()) {
            result.success(null)
            return
        }
        val clipType = clip?.description?.let { description ->
            (0 until description.mimeTypeCount).map(description::getMimeType).singleOrNull()
        }
        ClipboardWork.files.execute {
            val answer = copyAll(uris, clipType)
            mainThread.post { result.success(answer) }
        }
    }

    private fun copyAll(uris: List<Uri>, clipType: String?): Map<String, Any> {
        val resolver = context.contentResolver
        val folder = try {
            pasted.newFolder()
        } catch (error: IOException) {
            return filesAnswer(null, emptyList(), uris.map { failureOf(it, PasteFailure.UNREADABLE, resolver) })
        }
        val paths = mutableListOf<String>()
        val failures = mutableListOf<Map<String, String>>()
        val taken = mutableSetOf<String>()
        for (uri in uris) {
            if (uri.authority in ownAuthorities && uri.authority != ClipboardImageProvider.authorityOf(context)) {
                // Meteor's other providers answer it whatever the app that
                // copied the URI may read.
                failures.add(failureOf(uri, PasteFailure.PERMISSION_DENIED, resolver))
                continue
            }
            try {
                val type = resolver.getType(uri) ?: clipType?.takeUnless { it.contains('*') || it in TEXT_TYPES }
                val name = PastedFiles.withExtension(
                    displayName(uri, resolver),
                    type?.let { MimeTypeMap.getSingleton().getExtensionFromMimeType(it) },
                )
                paths.add(pasted.copy(folder, name, taken) { resolver.openInputStream(uri) }.path)
            } catch (error: Exception) {
                failures.add(failureOf(uri, PasteFailure.of(error), resolver))
            }
        }
        if (paths.isEmpty()) {
            folder.deleteRecursively()
        }
        return filesAnswer(folder.takeIf { paths.isNotEmpty() }, paths, failures)
    }

    private fun filesAnswer(folder: File?, paths: List<String>, failures: List<Map<String, String>>) =
        buildMap<String, Any> {
            put("kind", "files")
            put("paths", paths)
            put("failures", failures)
            folder?.let { put("temporaryDirectory", it.path) }
        }

    private fun failureOf(uri: Uri, failure: PasteFailure, resolver: ContentResolver) = mapOf(
        "name" to try {
            displayName(uri, resolver)
        } catch (error: Exception) {
            uri.lastPathSegment.orEmpty()
        },
        "error" to failure.code,
    )

    private fun displayName(uri: Uri, resolver: ContentResolver): String {
        resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && !cursor.isNull(index)) return cursor.getString(index)
            }
        }
        return uri.lastPathSegment.orEmpty()
    }

    private fun readOwnAuthorities(): Set<String> {
        val info = context.packageManager.getPackageInfo(context.packageName, PackageManager.GET_PROVIDERS)
        return info.providers.orEmpty().flatMap { it.authority.orEmpty().split(';') }.toSet()
    }

    companion object {
        private val TEXT_TYPES = setOf(
            ClipDescription.MIMETYPE_TEXT_PLAIN,
            ClipDescription.MIMETYPE_TEXT_HTML,
            ClipDescription.MIMETYPE_TEXT_INTENT,
        )

        private var clearedEarlierPastes = false

        /** Once per process, before any paste of it, on the same worker. */
        @Synchronized
        private fun clearEarlierPastes(pasted: PastedFiles) {
            if (clearedEarlierPastes) return
            clearedEarlierPastes = true
            ClipboardWork.files.execute(pasted::clear)
        }
    }
}
