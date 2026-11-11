package cc.lxy.meteor.files

import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

class ClipboardFilesTest {
    private lateinit var cache: File

    @Before
    fun createCache() {
        cache = Files.createTempDirectory("meteor_files_clipboard").toFile()
    }

    @After
    fun deleteCache() {
        cache.deleteRecursively()
    }

    @Test
    fun formatsAppsReadAreCopiedAsTheyAre() {
        val png = byteArrayOf(1)
        val gif = byteArrayOf(2)
        val (bytes, mimeType) = CopiedImages.contentOf(png, gif, "image/gif")
        assertArrayEquals(gif, bytes)
        assertEquals("image/gif", mimeType)
    }

    @Test
    fun otherFormatsAreCopiedAsPng() {
        val png = byteArrayOf(1)
        for (type in listOf("image/bmp", null)) {
            val (bytes, mimeType) = CopiedImages.contentOf(png, byteArrayOf(2), type)
            assertArrayEquals(png, bytes)
            assertEquals("image/png", mimeType)
        }
    }

    @Test
    fun aCopiedImageIsServedUnderItsName() {
        val images = CopiedImages(CopiedImages.directoryIn(cache))
        val name = images.newName("image/jpeg")
        images.store(name, byteArrayOf(7, 8))

        assertEquals("image/jpeg", CopiedImages.mimeTypeOf(name))
        assertEquals("image.jpg", CopiedImages.displayNameOf(name))
        assertArrayEquals(byteArrayOf(7, 8), images.fileNamed(name)?.readBytes())
    }

    @Test
    fun namesOutsideTheCopiedImagesAreNotServed() {
        val images = CopiedImages(CopiedImages.directoryIn(cache))
        val name = images.newName("image/png")
        images.store(name, byteArrayOf(1))
        File(images.directory, "notes.png").writeBytes(byteArrayOf(1))

        assertNull(images.fileNamed("notes.png"))
        assertNull(images.fileNamed("../copied_images/$name"))
        assertNull(images.fileNamed("$name.partial"))
        assertNull(images.fileNamed(null))
    }

    @Test
    fun onlyTheImagesStillOnTheClipboardAreKept() {
        val images = CopiedImages(CopiedImages.directoryIn(cache))
        val old = images.newName("image/png").also { images.store(it, byteArrayOf(1)) }
        val current = images.newName("image/png").also { images.store(it, byteArrayOf(2)) }
        val pending = images.newName("image/gif").also { images.store(it, byteArrayOf(3)) }

        images.keepOnly(setOf(current, pending))

        assertNull(images.fileNamed(old))
        assertTrue(images.fileNamed(current) != null)
        assertTrue(images.fileNamed(pending) != null)

        images.keepOnly(emptySet())
        assertEquals(0, images.directory.listFiles()?.size)
    }

    @Test
    fun failuresAreToldByTheirType() {
        assertEquals(PasteFailure.PERMISSION_DENIED, PasteFailure.of(SecurityException("x")))
        assertEquals(PasteFailure.MISSING, PasteFailure.of(FileNotFoundException("x")))
        assertEquals(PasteFailure.UNREADABLE, PasteFailure.of(IOException("x")))
        assertEquals(PasteFailure.UNREADABLE, PasteFailure.of(IllegalArgumentException("x")))
    }

    @Test
    fun pastedFilesGetSafeUniqueNames() {
        val pasted = PastedFiles(PastedFiles.rootIn(cache))
        val folder = pasted.newFolder()
        val taken = mutableSetOf<String>()

        val first = pasted.copy(folder, "../a.txt", taken) { stream("one") }
        val second = pasted.copy(folder, "../a.txt", taken) { stream("two") }

        assertEquals(folder, first.parentFile)
        assertEquals("_a.txt", first.name)
        assertEquals("_a (2).txt", second.name)
        assertEquals("two", second.readText())
    }

    @Test
    fun aFailedCopyLeavesNothingBehind() {
        val pasted = PastedFiles(PastedFiles.rootIn(cache))
        val folder = pasted.newFolder()
        val taken = mutableSetOf<String>()

        val error = runCatching {
            pasted.copy(folder, "a.png", taken) {
                object : InputStream() {
                    override fun read(): Int = throw IOException("gone")
                }
            }
        }.exceptionOrNull()
        val missing = runCatching { pasted.copy(folder, "b.png", taken) { null } }.exceptionOrNull()

        assertTrue(error is IOException)
        assertTrue(missing is FileNotFoundException)
        assertEquals(0, folder.listFiles()?.size)
        assertTrue(taken.isEmpty())
    }

    @Test
    fun clearingRemovesEveryEarlierPaste() {
        val pasted = PastedFiles(PastedFiles.rootIn(cache))
        val folder = pasted.newFolder()
        pasted.copy(folder, "a", mutableSetOf()) { stream("a") }

        pasted.clear()

        assertFalse(folder.exists())
    }

    @Test
    fun aNameWithoutExtensionGetsTheTypes() {
        assertEquals("1234.png", PastedFiles.withExtension("1234", "png"))
        assertEquals("photo.jpg", PastedFiles.withExtension("photo.jpg", "png"))
        assertEquals("1234", PastedFiles.withExtension("1234", null))
        assertEquals("pasted", PastedFiles.safeName(" "))
    }

    private fun stream(text: String) = ByteArrayInputStream(text.toByteArray())
}
