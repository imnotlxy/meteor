package cc.lxy.meteor.files

import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.util.UUID

/**
 * The images Meteor put on the clipboard, one file each in [directory],
 * which [ClipboardImageProvider] serves. A file stays until its image is no
 * longer the clipboard's; [keepOnly] removes the rest.
 */
internal class CopiedImages(val directory: File) {
    /** The name of a new file for an image of [mimeType]. */
    fun newName(mimeType: String): String = "${UUID.randomUUID()}.${extensionOf(mimeType)}"

    @Throws(IOException::class)
    fun store(name: String, bytes: ByteArray) {
        if (!directory.isDirectory && !directory.mkdirs()) {
            throw IOException("Could not create $directory")
        }
        val target = File(directory, name)
        val partial = File(directory, "$name.partial")
        try {
            partial.writeBytes(bytes)
            if (!partial.renameTo(target)) throw IOException("Could not write $target")
        } finally {
            partial.delete()
        }
    }

    /** The file for [name], when it names one of the copied images. */
    fun fileNamed(name: String?): File? {
        if (name == null || !NAME.matches(name)) return null
        return File(directory, name).takeIf { it.isFile }
    }

    /** Deletes every file but those named in [kept]. */
    fun keepOnly(kept: Set<String>) {
        directory.listFiles()?.forEach { file ->
            if (file.name !in kept) file.deleteRecursively()
        }
    }

    companion object {
        private val NAME = Regex("^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}\\.(png|jpg|gif|webp)$")

        /** The formats every image viewer reads, which a copy keeps as they are. */
        private val KEPT_FORMATS = setOf("image/png", "image/jpeg", "image/gif", "image/webp")

        fun directoryIn(cacheDir: File) = File(cacheDir, "meteor_files/copied_images")

        /**
         * The original when apps read its format, so that a GIF stays
         * animated; the PNG otherwise.
         */
        fun contentOf(png: ByteArray, original: ByteArray?, originalMimeType: String?): Pair<ByteArray, String> =
            if (original != null && originalMimeType in KEPT_FORMATS) {
                original to originalMimeType!!
            } else {
                png to "image/png"
            }

        fun mimeTypeOf(name: String?): String? = when (name?.substringAfterLast('.', "")) {
            "png" -> "image/png"
            "jpg" -> "image/jpeg"
            "gif" -> "image/gif"
            "webp" -> "image/webp"
            else -> null
        }

        /** What the file is called where an app shows or saves it. */
        fun displayNameOf(name: String): String = "image.${name.substringAfterLast('.')}"

        private fun extensionOf(mimeType: String) = when (mimeType) {
            "image/jpeg" -> "jpg"
            "image/gif" -> "gif"
            "image/webp" -> "webp"
            else -> "png"
        }
    }
}

/** Why a file on the clipboard could not be copied for sending. */
internal enum class PasteFailure(val code: String) {
    /** The app that copied it did not let Meteor read it. */
    PERMISSION_DENIED("permissionDenied"),

    /** It is gone, e.g. deleted since it was copied. */
    MISSING("missing"),
    UNREADABLE("unreadable");

    companion object {
        fun of(error: Exception): PasteFailure = when (error) {
            is SecurityException -> PERMISSION_DENIED
            is FileNotFoundException -> MISSING
            else -> UNREADABLE
        }
    }
}

/**
 * Copies of the files a paste took from the clipboard, each paste in a
 * folder of its own under [root] that Dart deletes once it is done with
 * them. A process starts by deleting what an earlier one left.
 */
internal class PastedFiles(private val root: File) {
    fun clear() {
        root.deleteRecursively()
    }

    @Throws(IOException::class)
    fun newFolder(): File {
        val folder = File(root, UUID.randomUUID().toString())
        if (!folder.mkdirs()) throw IOException("Could not create $folder")
        return folder
    }

    /**
     * Copies what [open] reads into [folder] as [name], made safe and unique
     * among [taken], and returns the copy.
     */
    @Throws(IOException::class)
    fun copy(folder: File, name: String, taken: MutableSet<String>, open: () -> InputStream?): File {
        val unique = uniqueName(safeName(name), taken)
        val target = File(folder, unique)
        try {
            val input = open() ?: throw FileNotFoundException("Nothing to read")
            input.use { source -> target.outputStream().use { source.copyTo(it) } }
        } catch (error: Exception) {
            target.delete()
            throw error
        }
        taken.add(unique)
        return target
    }

    companion object {
        private const val MAX_NAME_BYTES = 200

        fun rootIn(cacheDir: File) = File(cacheDir, "meteor_files/pasted")

        /** [name] without separators or control characters, and short enough for any file system. */
        fun safeName(name: String?): String {
            val cleaned = name.orEmpty()
                .replace(Regex("[/\\\\\\u0000-\\u001f]"), "_")
                .trim()
                .trimStart('.')
            var bounded = cleaned
            if (bounded.toByteArray().size > MAX_NAME_BYTES) {
                val extension = cleaned.substringAfterLast('.', "").takeIf { it.length in 1..16 }
                val suffix = extension?.let { ".$it" }.orEmpty()
                var stem = cleaned.removeSuffix(suffix)
                while ((stem + suffix).toByteArray().size > MAX_NAME_BYTES) stem = stem.dropLast(1)
                bounded = stem + suffix
            }
            return bounded.ifEmpty { "pasted" }
        }

        fun uniqueName(name: String, taken: Set<String>): String {
            if (name !in taken) return name
            val dot = name.lastIndexOf('.').takeIf { it > 0 }
            val stem = dot?.let { name.substring(0, it) } ?: name
            val extension = dot?.let { name.substring(it) }.orEmpty()
            var number = 2
            while ("$stem ($number)$extension" in taken) number++
            return "$stem ($number)$extension"
        }

        /**
         * [name] with the extension of [mimeType] when it has none, since the
         * app tells what a file is by its name.
         */
        fun withExtension(name: String, extension: String?): String =
            if (extension.isNullOrEmpty() || name.substringAfterLast('/').contains('.')) {
                name
            } else {
                "$name.$extension"
            }
    }
}
