package cc.lxy.meteor.applock

import org.junit.Assert.assertFalse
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

        cover.leftScreen()
        cover.cameBack()
        cover.showContent()

        assertFalse(cover.isCovering)
    }

    @Test
    fun `what Flutter said while away does not count`() {
        val cover = enabled()

        cover.leftScreen()
        cover.showContent()
        assertTrue(cover.isCovering)
        cover.cameBack()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `every time away covers anew`() {
        val cover = enabled()

        cover.leftScreen()
        cover.cameBack()
        cover.showContent()
        cover.leftScreen()
        cover.cameBack()

        assertTrue(cover.isCovering)
    }

    @Test
    fun `turning the lock off uncovers`() {
        val cover = enabled()

        cover.leftScreen()
        cover.setEnabled(false)

        assertFalse(cover.isCovering)
    }
}
