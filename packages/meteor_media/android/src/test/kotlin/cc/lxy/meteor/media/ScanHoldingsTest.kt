package cc.lxy.meteor.media

import java.nio.ByteBuffer
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class ScanHoldingsTest {
    private val log = CopyOnWriteArrayList<String>()

    /** A decoder whose reads the test holds up, to close the camera meanwhile. */
    private inner class HeldDecoder : QrFrameDecoder {
        val entered = CountDownLatch(1)
        val mayReturn = CountDownLatch(1)

        override fun offer(decoder: Long, plane: ByteBuffer, offset: Int, width: Int, height: Int, stride: Int): Boolean {
            log += "offer $decoder ${plane.get(0)} begins"
            entered.countDown()
            mayReturn.await()
            log += "offer $decoder ${plane.get(0)} ends"
            return true
        }

        override fun release(decoder: Long) {
            log += "release $decoder"
        }
    }

    /** The main thread as a queue the test runs when it chooses. */
    private class Main : Executor {
        private val tasks = ConcurrentLinkedQueue<Runnable>()

        override fun execute(task: Runnable) {
            tasks += task
        }

        fun runAll() {
            while (true) {
                (tasks.poll() ?: return).run()
            }
        }
    }

    private val decoder = HeldDecoder()
    private val analysisThread = Executors.newSingleThreadExecutor()
    private val main = Main()
    private val events = mutableListOf<ScanEvent>()
    private val progress = ScanProgress(events::add)
    private var firstFrames = 0
    private val holdings = ScanHoldings(
        decoder = 0x51,
        frames = decoder,
        analysisThread = analysisThread,
        main = main,
        onFirstFrame = {
            firstFrames++
            progress.frameArrived()
        },
        releaseTexture = { log += "texture released" },
    )
    private val window = LumaWindow(offset = 0, width = 1, height = 1, stride = 1)
    private val portrait = PreviewOrientation(960, 1280, 1, false)

    private fun plane(mark: Int): ByteBuffer = ByteBuffer.allocateDirect(1).put(0, mark.toByte())

    /** As the session closes: Dart hears nothing more, then the holdings go. */
    private fun closeSession() {
        progress.close()
        holdings.close()
    }

    private fun analysisThreadEnded() {
        assertTrue(analysisThread.awaitTermination(1, TimeUnit.MINUTES))
    }

    @After
    fun stopAnalysisThread() {
        decoder.mayReturn.countDown()
        analysisThread.shutdownNow()
    }

    @Test
    fun theDecoderIsReleasedOnlyAfterTheFrameItStillReads() {
        analysisThread.execute { holdings.frame(plane(1), window) }
        decoder.entered.await()

        closeSession()
        closeSession()
        assertEquals(listOf("offer 81 1 begins", "texture released"), log)

        decoder.mayReturn.countDown()
        analysisThreadEnded()
        assertEquals(
            listOf("offer 81 1 begins", "texture released", "offer 81 1 ends", "release 81"),
            log,
        )
    }

    @Test
    fun aFrameHandedOverBeforeClosingIsStillReadAheadOfTheRelease() {
        analysisThread.execute { holdings.frame(plane(1), window) }
        decoder.entered.await()
        analysisThread.execute { holdings.frame(plane(2), window) }

        closeSession()
        decoder.mayReturn.countDown()
        analysisThreadEnded()

        assertEquals(
            listOf("offer 81 1 ends", "offer 81 2 begins", "offer 81 2 ends", "release 81"),
            log.filter { it != "texture released" }.drop(1),
        )
    }

    @Test
    fun aFrameArrivingAfterTheReleaseTouchesNoDecoder() {
        decoder.mayReturn.countDown()
        closeSession()
        analysisThreadEnded()
        log.clear()

        holdings.frame(plane(3), window)
        main.runAll()

        assertEquals(emptyList<String>(), log)
        assertEquals(emptyList<ScanEvent>(), events)
    }

    @Test
    fun theFirstFrameStartsThePreviewOnce() {
        decoder.mayReturn.countDown()
        progress.oriented(portrait)

        analysisThread.submit { holdings.frame(plane(1), null) }.get()
        analysisThread.submit { holdings.frame(plane(2), window) }.get()
        main.runAll()

        assertEquals(1, firstFrames)
        assertEquals(listOf<ScanEvent>(ScanEvent.Started(portrait)), events)
        assertEquals(listOf("offer 81 2 begins", "offer 81 2 ends"), log)
    }

    @Test
    fun aFirstFrameStillBeingReadWhenClosingStartsNoPreview() {
        progress.oriented(portrait)
        analysisThread.execute { holdings.frame(plane(1), window) }
        decoder.entered.await()

        closeSession()
        decoder.mayReturn.countDown()
        analysisThreadEnded()
        main.runAll()

        assertEquals(emptyList<ScanEvent>(), events)
    }

    @Test
    fun theTextureOutlivesEverySurfaceTheCameraStillHas() {
        decoder.mayReturn.countDown()
        holdings.surfaceLent()
        holdings.surfaceLent()
        holdings.surfaceReturned()

        closeSession()
        assertEquals(emptyList<String>(), log.filter { it == "texture released" })

        holdings.surfaceReturned()
        assertEquals(listOf("texture released"), log.filter { it == "texture released" })
    }

    @Test
    fun surfacesComingBackWhileOpenKeepTheTexture() {
        decoder.mayReturn.countDown()
        holdings.surfaceLent()
        holdings.surfaceReturned()
        holdings.surfaceLent()
        holdings.surfaceReturned()
        assertEquals(emptyList<String>(), log.toList())

        closeSession()
        closeSession()
        analysisThreadEnded()

        assertEquals(listOf("texture released", "release 81"), log.sorted().reversed())
    }
}
