package cc.lxy.meteor.files

import android.content.ContentProvider
import android.content.ContentValues
import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import java.io.FileNotFoundException

/**
 * Serves the images Meteor copied, read-only, to the apps the clipboard
 * grants them to; it is not exported, so no other app reaches it otherwise.
 */
class ClipboardImageProvider : ContentProvider() {
    private val images by lazy { CopiedImages(CopiedImages.directoryIn(requireContext().cacheDir)) }

    override fun onCreate() = true

    override fun getType(uri: Uri): String? = CopiedImages.mimeTypeOf(nameOf(uri))

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Copied images are read-only")
        val file = images.fileNamed(nameOf(uri)) ?: throw FileNotFoundException("No copied image $uri")
        return ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? {
        val file = images.fileNamed(nameOf(uri)) ?: return null
        val columns = (projection ?: arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE))
            .filter { it == OpenableColumns.DISPLAY_NAME || it == OpenableColumns.SIZE }
        return MatrixCursor(columns.toTypedArray(), 1).apply {
            addRow(
                columns.map {
                    if (it == OpenableColumns.DISPLAY_NAME) CopiedImages.displayNameOf(file.name) else file.length()
                },
            )
        }
    }

    override fun insert(uri: Uri, values: ContentValues?): Uri? = null

    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?) = 0

    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0

    companion object {
        fun authorityOf(context: Context) = "${context.packageName}.meteor_files.clipboard"

        fun uriOf(context: Context, name: String): Uri =
            Uri.Builder().scheme("content").authority(authorityOf(context)).appendPath(name).build()

        /** Only a single segment names an image, so nothing reaches outside their folder. */
        private fun nameOf(uri: Uri): String? = uri.pathSegments.singleOrNull()
    }
}
