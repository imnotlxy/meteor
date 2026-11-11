package cc.lxy.meteor.files

import java.io.File
import java.nio.file.Files
import java.util.ArrayDeque
import java.util.concurrent.Executor
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Before
import org.junit.Test

class ImageCopiesTest {
    private class Queue : Executor {
        val tasks = ArrayDeque<Runnable>()

        override fun execute(task: Runnable) {
            tasks.add(task)
        }

        fun runOne() = tasks.poll()?.run() != null
    }

    private lateinit var cache: File
    private lateinit var images: CopiedImages
    private val files = Queue()
    private val main = Queue()
    private val published = mutableListOf<String>()
    private var refuse = false
    private lateinit var copies: ImageCopies

    @Before
    fun createCopies() {
        cache = Files.createTempDirectory("meteor_files_copies").toFile()
        images = CopiedImages(CopiedImages.directoryIn(cache))
        copies = ImageCopies(images, files, main) { name, _ ->
            if (!refuse) published.add(name)
            !refuse
        }
    }

    @After
    fun deleteCache() {
        cache.deleteRecursively()
    }

    /** Runs the work, [first] whenever it has some, checking after each step. */
    private fun runAll(first: Queue) {
        val second = if (first === files) main else files
        while (first.runOne() || second.runOne()) {
            published.lastOrNull()?.let {
                assertNotNull("the clipboard's image $it is there", images.fileNamed(it))
            }
        }
    }

    private fun stored() = images.directory.listFiles().orEmpty().map { it.name }.toSet()

    @Test
    fun anEarlierCopyLeavesTheImageOfALaterOneThatIsOnTheClipboard() {
        for (first in listOf(files, main)) {
            published.clear()
            val answers = mutableListOf<Boolean>()

            copies.copy(byteArrayOf(1), "image/png") { answers.add(it) }
            copies.copy(byteArrayOf(2), "image/gif") { answers.add(it) }
            runAll(first)

            assertEquals(listOf(true, true), answers)
            assertEquals(2, published.size)
            assertEquals(setOf(published.last()), stored())
            assertEquals(2, images.fileNamed(published.last())?.readBytes()?.single()?.toInt())
        }
    }

    @Test
    fun aSweepKeepsTheClipboardsImageAndTheOneBeingCopied() {
        copies.copy(byteArrayOf(1), "image/png") {}
        runAll(main)
        val onClipboard = published.single()
        copies.copy(byteArrayOf(2), "image/png") {}
        files.runOne()
        val beingCopied = stored().single { it != onClipboard }

        copies.sweep(onClipboard)
        main.runOne()
        files.runOne()
        assertEquals(setOf(onClipboard, beingCopied), stored())

        runAll(files)
        assertEquals(setOf(beingCopied), stored())
    }

    @Test
    fun aCopyTheClipboardRefusesLeavesNothingAndTheNextOneGoesOn() {
        val answers = mutableListOf<Boolean>()
        refuse = true
        copies.copy(byteArrayOf(1), "image/png") { answers.add(it) }
        runAll(files)
        assertEquals(listOf(false), answers)
        assertEquals(emptySet<String>(), stored())

        refuse = false
        copies.copy(byteArrayOf(2), "image/png") { answers.add(it) }
        runAll(files)
        assertEquals(listOf(false, true), answers)
        assertEquals(setOf(published.single()), stored())
    }
}
