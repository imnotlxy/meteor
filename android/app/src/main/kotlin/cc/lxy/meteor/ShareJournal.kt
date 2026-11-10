package cc.lxy.meteor

import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.DataInputStream
import java.io.DataOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.Executor

/** What another app shared, as it arrived: still to be copied. */
internal data class ShareRequest(
    val id: String,
    val text: String?,
    val uris: List<String>,
    val typeHint: String?,
)

internal data class SharedFile(
    val path: String,
    val name: String,
    val mimeType: String?,
    val size: Long,
)

/** A share whose files are copied, ready for Dart. */
internal data class Share(
    val id: String,
    val text: String?,
    val files: List<SharedFile>,
    val unreadableCount: Int,
) {
    fun toMap(): Map<String, Any?> = mapOf(
        "id" to id,
        "text" to text,
        "files" to files.map {
            mapOf("path" to it.path, "name" to it.name, "mimeType" to it.mimeType, "size" to it.size)
        },
        "unreadableCount" to unreadableCount,
    )
}

/**
 * Every share from the moment it arrives until Dart finishes it, and the
 * copies of its files under [root].
 *
 * A share has its record before its files are copied, and [save] holds every
 * record, so a process killed in the middle of a copy loses none: [restore]
 * copies the sender's URIs again, which the restored activity may still read.
 * A copy that completed writes its result next to its files before anyone
 * hears of it, and [restore] takes that over instead of copying again, even
 * when the state was saved while the copy still ran.
 *
 * Records are touched on the [main] thread only; copies and deletions run one
 * after another on [background], in the order they were asked for.
 */
internal class ShareJournal(
    private val root: File,
    private val background: Executor,
    private val main: Executor,
    private val copy: (ShareRequest, File) -> Share,
) {
    /** Told of each share once its files are copied. */
    var onReady: (Share) -> Unit = {}

    private class Record(val request: ShareRequest, var share: Share?)

    private val records = LinkedHashMap<String, Record>()

    fun start(request: ShareRequest) {
        records[request.id] = Record(request, null)
        copyInBackground(request)
    }

    /** The shares ready for Dart, the oldest first. */
    fun ready(): List<Share> = records.values.mapNotNull { it.share }

    fun finish(id: String) {
        records.remove(id)
        background.execute { delete(id) }
    }

    /** Deletes the copies of shares this process holds no record of. */
    fun removeOrphans() {
        val kept = records.keys.toSet()
        background.execute {
            root.listFiles()
                .orEmpty()
                .map { it.name.substringBefore('.') }
                .filter { it !in kept }
                .toSet()
                .forEach(::delete)
        }
    }

    fun save(): ByteArray? {
        if (records.isEmpty()) return null
        val bytes = ByteArrayOutputStream()
        DataOutputStream(bytes).use { out ->
            out.writeInt(records.size)
            for (record in records.values) {
                out.writeRequest(record.request)
                out.writeOptional(record.share) { writeShare(it) }
            }
        }
        return bytes.toByteArray()
    }

    /**
     * Takes over the records [saved] by an earlier process, or by this one
     * for an activity it recreates, which keeps those it still holds.
     */
    fun restore(saved: ByteArray) {
        val restored = try {
            DataInputStream(ByteArrayInputStream(saved)).use { input ->
                List(input.readInt()) {
                    Record(input.readRequest(), input.readOptional { readShare() })
                }
            }
        } catch (error: IOException) {
            return
        }
        for (record in restored) {
            if (record.request.id in records) continue
            records[record.request.id] = record
            if (record.share == null) copyInBackground(record.request)
        }
    }

    private fun copyInBackground(request: ShareRequest) {
        background.execute {
            val share = completedCopy(request.id) ?: run {
                val folder = File(root, request.id)
                // What a killed process left of this copy.
                folder.deleteRecursively()
                copy(request, folder).also(::recordCompleted)
            }
            main.execute {
                val record = records[request.id]
                if (record == null) {
                    background.execute { delete(request.id) }
                } else if (record.share == null) {
                    record.share = share
                    onReady(share)
                }
            }
        }
    }

    private fun completedFile(id: String) = File(root, "$id.share")

    private fun completedCopy(id: String): Share? {
        val file = completedFile(id)
        if (!file.isFile) return null
        return try {
            DataInputStream(file.inputStream().buffered()).use { it.readShare() }
        } catch (error: IOException) {
            null
        }
    }

    private fun recordCompleted(share: Share) {
        root.mkdirs()
        val partial = File(root, "${share.id}.share.partial")
        try {
            DataOutputStream(FileOutputStream(partial).buffered()).use { it.writeShare(share) }
            if (!partial.renameTo(completedFile(share.id))) partial.delete()
        } catch (error: IOException) {
            partial.delete()
        }
    }

    private fun delete(id: String) {
        File(root, id).deleteRecursively()
        File(root, "$id.share").delete()
        File(root, "$id.share.partial").delete()
    }
}

/**
 * Copies what [open] reads into [target], which [create] opens, and makes the
 * copy into a result with [describe]. [target] is kept only when this returns
 * one: a copy that fails on either side, or whose result can't be made, is
 * deleted at once rather than kept until its share is finished.
 */
internal fun <T> copyIntoFile(
    target: File,
    open: () -> InputStream?,
    describe: (size: Long) -> T,
    create: (File) -> OutputStream = ::FileOutputStream,
): T? {
    val input = open() ?: return null
    try {
        val size = input.use { source -> create(target).use { source.copyTo(it) } }
        return describe(size)
    } catch (error: Throwable) {
        target.delete()
        throw error
    }
}

/**
 * The name a shared file is kept under, which is also the name it is sent
 * with: what the sender called it, without anything that would leave the
 * share's folder or that file systems refuse.
 */
internal fun safeFileName(name: String?): String {
    val cleaned = name.orEmpty()
        .replace(Regex("[/\\\\\\u0000-\\u001f]"), "_")
        .trim()
        .trimStart('.')
    val bounded = if (cleaned.toByteArray().size <= MAX_NAME_BYTES) {
        cleaned
    } else {
        val extension = cleaned.substringAfterLast('.', "").takeIf { it.length in 1..16 }
        val suffix = extension?.let { ".$it" }.orEmpty()
        var stem = cleaned.removeSuffix(suffix)
        while ((stem + suffix).toByteArray().size > MAX_NAME_BYTES) {
            stem = stem.dropLast(1)
        }
        stem + suffix
    }
    return bounded.ifEmpty { "shared" }
}

/** [name], numbered when another file of the share took it already. */
internal fun uniqueFileName(name: String, taken: Set<String>): String {
    if (name !in taken) return name
    val dot = name.lastIndexOf('.').takeIf { it > 0 }
    val stem = dot?.let { name.substring(0, it) } ?: name
    val extension = dot?.let { name.substring(it) }.orEmpty()
    var number = 2
    while ("$stem ($number)$extension" in taken) number++
    return "$stem ($number)$extension"
}

private const val MAX_NAME_BYTES = 200

private fun DataOutputStream.writeString(value: String) {
    val bytes = value.toByteArray()
    writeInt(bytes.size)
    write(bytes)
}

private fun DataInputStream.readString(): String {
    val bytes = ByteArray(readInt())
    readFully(bytes)
    return String(bytes)
}

private fun <T> DataOutputStream.writeOptional(value: T?, writeValue: DataOutputStream.(T) -> Unit) {
    writeBoolean(value != null)
    if (value != null) writeValue(value)
}

private fun <T> DataInputStream.readOptional(readValue: DataInputStream.() -> T): T? =
    if (readBoolean()) readValue() else null

private fun DataOutputStream.writeRequest(request: ShareRequest) {
    writeString(request.id)
    writeOptional(request.text) { writeString(it) }
    writeInt(request.uris.size)
    request.uris.forEach { writeString(it) }
    writeOptional(request.typeHint) { writeString(it) }
}

private fun DataInputStream.readRequest() = ShareRequest(
    id = readString(),
    text = readOptional { readString() },
    uris = List(readInt()) { readString() },
    typeHint = readOptional { readString() },
)

private fun DataOutputStream.writeShare(share: Share) {
    writeString(share.id)
    writeOptional(share.text) { writeString(it) }
    writeInt(share.unreadableCount)
    writeInt(share.files.size)
    for (file in share.files) {
        writeString(file.path)
        writeString(file.name)
        writeOptional(file.mimeType) { writeString(it) }
        writeLong(file.size)
    }
}

private fun DataInputStream.readShare() = Share(
    id = readString(),
    text = readOptional { readString() },
    unreadableCount = readInt(),
    files = List(readInt()) {
        SharedFile(
            path = readString(),
            name = readString(),
            mimeType = readOptional { readString() },
            size = readLong(),
        )
    },
)
