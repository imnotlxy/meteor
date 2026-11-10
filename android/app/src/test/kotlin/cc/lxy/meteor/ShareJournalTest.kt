package cc.lxy.meteor

import java.io.ByteArrayInputStream
import java.io.File
import java.io.FileOutputStream
import java.io.FilterInputStream
import java.io.FilterOutputStream
import java.io.IOException
import java.io.InputStream
import java.nio.file.Files
import java.util.concurrent.Executor
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test

/** Runs what it is given only when told to, like a thread that is behind. */
private class QueuedExecutor : Executor {
    private val queue = ArrayDeque<Runnable>()

    override fun execute(command: Runnable) {
        queue.addLast(command)
    }

    fun runAll() {
        while (queue.isNotEmpty()) queue.removeFirst().run()
    }

    /** What a killed process never got to. */
    fun drop() = queue.clear()

    fun isIdle() = queue.isEmpty()
}

class ShareJournalTest {
    private lateinit var root: File
    private val background = QueuedExecutor()
    private val main = QueuedExecutor()
    private val copies = mutableListOf<String>()
    private val ready = mutableListOf<Share>()

    @Before
    fun createRoot() {
        root = Files.createTempDirectory("share_journal").toFile()
    }

    @After
    fun deleteRoot() {
        root.deleteRecursively()
    }

    /** A journal of a process, which copies each URI into a file of its name. */
    private fun journal() = ShareJournal(root, background, main) { request, folder ->
        copies.add(request.id)
        folder.mkdirs()
        val files = request.uris.map { uri ->
            val file = File(folder, uri.substringAfterLast('/'))
            file.writeText(uri)
            SharedFile(file.path, file.name, "text/plain", file.length())
        }
        Share(request.id, request.text, files, 0)
    }.apply { onReady = { ready.add(it) } }

    private fun request(id: String, vararg uris: String) =
        ShareRequest(id, null, uris.toList(), null)

    private fun settle() {
        while (!background.isIdle() || !main.isIdle()) {
            background.runAll()
            main.runAll()
        }
    }

    @Test
    fun aShareSavedWhileItsFilesAreCopiedIsCopiedAgainAfterARestart() {
        val first = journal()
        first.start(request("big", "content://sender/video.mp4"))
        val saved = first.save()!!
        // The process dies before the copy runs, or while it runs.
        File(root, "big").mkdirs()
        File(root, "big/video.mp4").writeText("half")
        background.drop()

        val restored = journal()
        restored.restore(saved)
        settle()

        assertEquals(listOf("big"), copies)
        assertEquals(listOf("big"), ready.map { it.id })
        assertEquals("content://sender/video.mp4", File(root, "big/video.mp4").readText())
        assertEquals(listOf("big"), restored.ready().map { it.id })
    }

    @Test
    fun aCopyCompletedAfterTheStateWasSavedIsTakenOverAfterARestart() {
        val first = journal()
        first.start(request("done", "content://sender/a.png", "content://sender/b.png"))
        val saved = first.save()!!
        // The copy completes in the background, and the process is killed
        // before the main thread hears of it.
        background.runAll()
        main.drop()

        val restored = journal()
        restored.restore(saved)
        settle()

        assertEquals("copied once only", listOf("done"), copies)
        assertEquals(listOf("a.png", "b.png"), ready.single().files.map { it.name })
        assertTrue(File(root, "done/a.png").isFile)
    }

    @Test
    fun allSharesReadyBeforeDartListensAreOffered() {
        val journal = journal()
        journal.start(request("older", "content://sender/a.png"))
        journal.start(request("newer", "content://sender/b.png"))
        settle()

        assertEquals(listOf("older", "newer"), journal.ready().map { it.id })

        journal.finish("older")
        journal.removeOrphans()
        settle()

        assertFalse(File(root, "older").exists())
        assertFalse(File(root, "older.share").exists())
        assertTrue(File(root, "newer/b.png").isFile)
        assertEquals(listOf("newer"), journal.ready().map { it.id })
    }

    @Test
    fun copiesNoRecordRefersToAreRemoved() {
        File(root, "killed").mkdirs()
        File(root, "killed/a.png").writeText("x")
        File(root, "killed.share").writeText("x")
        val journal = journal()
        journal.start(request("kept", "content://sender/b.png"))

        journal.removeOrphans()
        settle()

        assertFalse(File(root, "killed").exists())
        assertFalse(File(root, "killed.share").exists())
        assertTrue(File(root, "kept/b.png").isFile)
    }

    @Test
    fun aRecreatedActivityKeepsTheRecordsOfItsProcess() {
        val journal = journal()
        journal.start(request("running", "content://sender/a.png"))
        val saved = journal.save()!!

        journal.restore(saved)
        settle()

        assertEquals("the running copy is not started twice", listOf("running"), copies)
        assertEquals(listOf("running"), ready.map { it.id })
    }

    @Test
    fun nothingIsSavedWithoutShares() {
        assertNull(journal().save())
    }
}

class CopyIntoFileTest {
    private lateinit var folder: File

    @Before
    fun createFolder() {
        folder = Files.createTempDirectory("copy_into_file").toFile()
    }

    @After
    fun deleteFolder() {
        folder.deleteRecursively()
    }

    private val target get() = File(folder, "shared.bin")

    private fun failsWithIOException(block: () -> Unit) {
        try {
            block()
            fail("expected an IOException")
        } catch (error: IOException) {
            // The share counts the file as unreadable.
        }
    }

    @Test
    fun keepsACompleteCopy() {
        val size = copyIntoFile(target, { ByteArrayInputStream(ByteArray(10)) }, { it })

        assertEquals(10L, size)
        assertEquals(10L, target.length())
    }

    @Test
    fun aReadCutShortLeavesNothing() {
        val source: InputStream = object : FilterInputStream(ByteArrayInputStream(ByteArray(64 * 1024))) {
            var read = 0

            override fun read(b: ByteArray, off: Int, len: Int): Int {
                if (read > 0) throw IOException("the sender went away")
                return super.read(b, off, len).also { read += it }
            }
        }

        failsWithIOException { copyIntoFile(target, { source }, { it }) }

        assertFalse(target.exists())
    }

    @Test
    fun aWriteThatFailsLeavesNothing() {
        failsWithIOException {
            copyIntoFile(
                target,
                open = { ByteArrayInputStream(ByteArray(64 * 1024)) },
                describe = { it },
                create = { file ->
                    object : FilterOutputStream(FileOutputStream(file)) {
                        var written = 0

                        override fun write(b: ByteArray, off: Int, len: Int) {
                            if (written > 0) throw IOException("no space left")
                            out.write(b, off, len)
                            written += len
                        }
                    }
                },
            )
        }

        assertFalse(target.exists())
    }

    @Test
    fun aCopyWhoseDetailsCannotBeReadLeavesNothing() {
        try {
            copyIntoFile<Long>(
                target,
                { ByteArrayInputStream(ByteArray(10)) },
                { throw SecurityException("the grant ended") },
            )
            fail("expected a SecurityException")
        } catch (error: SecurityException) {
            assertFalse(target.exists())
        }
    }

    @Test
    fun nothingToReadCreatesNothing() {
        assertNull(copyIntoFile(target, { null }, { it }))
        assertFalse(target.exists())
    }
}
