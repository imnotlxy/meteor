package cc.lxy.meteor.media

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class LumaWindowTest {
    private fun whole(capacity: Int, rowStride: Int, width: Int, height: Int) =
        LumaWindow.of(capacity, rowStride, pixelStride = 1, 0, 0, width, height)

    @Test
    fun aTightPlaneIsReadWhole() {
        assertEquals(LumaWindow(offset = 0, width = 640, height = 480, stride = 640), whole(640 * 480, 640, 640, 480))
    }

    @Test
    fun paddedRowsKeepTheirStride() {
        assertEquals(LumaWindow(0, 222, 100, 256), whole(256 * 100, 256, 222, 100))
    }

    @Test
    fun theLastRowMayEndWithItsLastPixel() {
        val capacity = 256 * 99 + 222
        assertEquals(LumaWindow(0, 222, 100, 256), whole(capacity, 256, 222, 100))
        assertNull(whole(capacity - 1, 256, 222, 100))
    }

    @Test
    fun aCropStartsAtItsFirstPixel() {
        val window = LumaWindow.of(
            capacity = 256 * 100,
            rowStride = 256,
            pixelStride = 1,
            cropLeft = 16,
            cropTop = 10,
            cropWidth = 200,
            cropHeight = 80,
        )
        assertEquals(LumaWindow(offset = 10 * 256 + 16, width = 200, height = 80, stride = 256), window)
    }

    @Test
    fun aCropReachingPastThePlaneIsRefused() {
        assertNull(LumaWindow.of(256 * 100, 256, 1, 100, 0, 200, 80))
        assertNull(LumaWindow.of(256 * 100, 256, 1, 0, 30, 200, 80))
        assertNull(LumaWindow.of(256 * 100, 256, 1, -1, 0, 200, 80))
        assertNull(LumaWindow.of(256 * 100, 256, 1, 0, -1, 200, 80))
    }

    @Test
    fun anEmptyCropIsRefused() {
        assertNull(whole(256 * 100, 256, 0, 100))
        assertNull(whole(256 * 100, 256, 222, 0))
    }

    @Test
    fun interleavedSamplesAreRefused() {
        assertNull(LumaWindow.of(640 * 480 * 2, 1280, pixelStride = 2, 0, 0, 640, 480))
    }

    @Test
    fun sizesBeyondAnIntDoNotWrapAround() {
        assertNull(whole(Int.MAX_VALUE, Int.MAX_VALUE, Int.MAX_VALUE, Int.MAX_VALUE))
        assertNull(LumaWindow.of(Int.MAX_VALUE, 4096, 1, Int.MAX_VALUE, 0, 2, 2))
    }
}
