package cc.lxy.meteor.applock

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class ContentCoverTest {
    private fun enabled() = ContentCover().apply {
        setEnabled(true)
        cameBack()
    }

    @Test
    fun `nothing is covered while the lock is off`() {
        val cover = ContentCover().apply { cameBack() }

        cover.leftScreen()

        assertFalse(cover.isCovering)
    }

    @Test
    fun `leaving the screen covers`() {
        val cover = enabled()

        cover.leftScreen()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `coming back alone does not uncover`() {
        val cover = enabled()

        cover.leftScreen()
        cover.cameBack()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `Flutter uncovers once the activity is back`() {
        val cover = enabled()

        val covering = cover.leftScreen()
        cover.cameBack()
        cover.showContent(covering)

        assertFalse(cover.isCovering)
    }

    @Test
    fun `what Flutter said while away does not count`() {
        val cover = enabled()

        val covering = cover.leftScreen()
        cover.showContent(covering)
        assertTrue(cover.isCovering)
        cover.cameBack()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `every time away covers anew`() {
        val cover = enabled()

        val covering = cover.leftScreen()
        cover.cameBack()
        cover.showContent(covering)
        cover.leftScreen()
        cover.cameBack()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `what Flutter says about an earlier return does not uncover this one`() {
        val cover = enabled()

        val earlier = cover.leftScreen()
        cover.cameBack()
        val latest = cover.leftScreen()
        cover.cameBack()
        cover.showContent(earlier)

        assertTrue(cover.isCovering)
        cover.showContent(latest)
        assertFalse(cover.isCovering)
    }

    @Test
    fun `a covering nobody numbered does not come off`() {
        val cover = enabled()

        cover.leftScreen()
        cover.cameBack()
        cover.showContent(null)

        assertTrue(cover.isCovering)
    }

    @Test
    fun `only a covering has a number`() {
        val cover = ContentCover().apply { cameBack() }

        assertNull(cover.leftScreen())
        cover.setEnabled(true)
        val first = cover.leftScreen()
        cover.cameBack()

        assertEquals(first!! + 1, cover.leftScreen())
    }

    @Test
    fun `turning the lock off uncovers`() {
        val cover = enabled()

        cover.leftScreen()
        cover.setEnabled(false)

        assertFalse(cover.isCovering)
    }
}
