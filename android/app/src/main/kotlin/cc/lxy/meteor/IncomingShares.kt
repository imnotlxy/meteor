package cc.lxy.meteor

import android.content.ContentResolver
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executor
import java.util.concurrent.Executors

/**
 * Passes what other apps share with Meteor to Dart on the
 * `cc.lxy.meteor/shared_content` channel.
 *
 * Shared files are copied into the cache while the sender's grant still
 * holds, and Dart only ever sees those copies. [ShareJournal] keeps each
 * share from its arrival until Dart reports with `finish` that it was sent or
 * dropped, which deletes its copies, across a recreated activity and a
 * restored process. `listen` answers with every share ready by then, the
 * latest last, so Dart drops all but that one; copies of shares no record
 * refers to any more, e.g. of a process that was killed, go then too.
 *
 * There is one per process, so that a copy still running when the activity is
 * recreated reaches the new one.
 */
internal class IncomingShares private constructor(private val context: Context) {
    private var channel: MethodChannel? = null
    private var isDartListening = false
    private val mainThread = Handler(Looper.getMainLooper())
    private val journal = ShareJournal(
        root = File(context.cacheDir, DIRECTORY),
        background = Executors.newSingleThreadExecutor(),
        main = Executor { mainThread.post(it) },
        copy = ::copyShare,
    ).apply { onReady = ::deliver }

    private val ownAuthorities: Set<String> by lazy(::readOwnAuthorities)

    fun attach(engine: FlutterEngine) {
        isDartListening = false
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "listen" -> {
                        isDartListening = true
                        journal.removeOrphans()
                        result.success(journal.ready().map { it.toMap() })
                    }
                    "finish" -> {
                        (call.arguments as? String)?.let(journal::finish)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_SEND && intent.action != Intent.ACTION_SEND_MULTIPLE) {
            return
        }
        val text = sharedText(intent)
        val uris = sharedUris(intent)
        if (text == null && uris.isEmpty()) {
            return
        }
        journal.start(
            ShareRequest(
                id = UUID.randomUUID().toString(),
                text = text,
                uris = uris.map(Uri::toString),
                typeHint = intent.type,
            ),
        )
    }

    fun save(outState: Bundle) {
        journal.save()?.let { outState.putByteArray(SAVED_SHARES, it) }
    }

    fun restore(savedState: Bundle) {
        savedState.getByteArray(SAVED_SHARES)?.let(journal::restore)
    }

    private fun deliver(share: Share) {
        if (isDartListening) {
            channel?.invokeMethod("receive", share.toMap())
        }
    }

    /**
     * Meteor's own providers answer it whatever the sender may read, so an
     * app sharing one of their URIs could have Meteor send its private files.
     */
    private fun readOwnAuthorities(): Set<String> {
        val info = context.packageManager.getPackageInfo(
            context.packageName,
            PackageManager.GET_PROVIDERS,
        )
        return info.providers.orEmpty()
            .flatMap { it.authority.orEmpty().split(';') }
            .toSet()
    }

    private fun copyShare(request: ShareRequest, folder: File): Share {
        val resolver = context.contentResolver
        val files = mutableListOf<SharedFile>()
        var unreadable = 0
        val takenNames = mutableSetOf<String>()
        for (uri in request.uris.map(Uri::parse)) {
            if (uri.scheme != ContentResolver.SCHEME_CONTENT || uri.authority in ownAuthorities) {
                unreadable++
                continue
            }
            val copied = try {
                copyFile(uri, folder, takenNames, request.typeHint, resolver)
            } catch (error: IOException) {
                null
            } catch (error: SecurityException) {
                null
            } catch (error: IllegalArgumentException) {
                null
            }
            if (copied == null) unreadable++ else files.add(copied)
        }
        return Share(request.id, request.text, files, unreadable)
    }

    private fun copyFile(
        uri: Uri,
        folder: File,
        takenNames: MutableSet<String>,
        typeHint: String?,
        resolver: ContentResolver,
    ): SharedFile? {
        val name = uniqueFileName(safeFileName(displayName(uri, resolver)), takenNames)
        if (!folder.isDirectory && !folder.mkdirs()) {
            throw IOException("Could not create $folder")
        }
        val target = File(folder, name)
        return copyIntoFile(
            target,
            open = { resolver.openInputStream(uri) },
            describe = { size ->
                val mimeType = resolver.getType(uri) ?: typeHint?.takeUnless { it.contains('*') }
                SharedFile(target.path, name, mimeType, size)
            },
        )?.also { takenNames.add(name) }
    }

    private fun displayName(uri: Uri, resolver: ContentResolver): String? {
        val columns = arrayOf(OpenableColumns.DISPLAY_NAME)
        resolver.query(uri, columns, null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) {
                val index = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (index >= 0 && !cursor.isNull(index)) return cursor.getString(index)
            }
        }
        return uri.lastPathSegment
    }

    private fun sharedText(intent: Intent): String? {
        val text = intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()
            ?: intent.getCharSequenceArrayListExtra(Intent.EXTRA_TEXT)?.joinToString("\n")
        return text?.takeIf { it.isNotBlank() }
    }

    @Suppress("DEPRECATION")
    private fun sharedUris(intent: Intent): List<Uri> {
        val fromExtras: List<Uri> = if (intent.action == Intent.ACTION_SEND_MULTIPLE) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)
            }.orEmpty().filterNotNull()
        } else {
            listOfNotNull(
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)
                },
            )
        }
        if (fromExtras.isNotEmpty()) return fromExtras
        val clip = intent.clipData ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }

    companion object {
        private const val CHANNEL = "cc.lxy.meteor/shared_content"
        private const val SAVED_SHARES = "cc.lxy.meteor.shared_content.records"
        private const val DIRECTORY = "shared_content"

        @Volatile
        private var instance: IncomingShares? = null

        fun of(context: Context): IncomingShares =
            instance ?: synchronized(this) {
                instance ?: IncomingShares(context.applicationContext).also { instance = it }
            }
    }
}
