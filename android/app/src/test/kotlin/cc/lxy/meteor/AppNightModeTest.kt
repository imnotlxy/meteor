package cc.lxy.meteor

import android.app.UiModeManager
import android.os.Build
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AppNightModeTest {
    @Test
    fun followingTheSystemLeavesTheNightModeToIt() {
        assertEquals(UiModeManager.MODE_NIGHT_AUTO, applicationNightMode("system"))
    }

    @Test
    fun aChosenModeIsTheAppsNightMode() {
        assertEquals(UiModeManager.MODE_NIGHT_NO, applicationNightMode("light"))
        assertEquals(UiModeManager.MODE_NIGHT_YES, applicationNightMode("dark"))
    }

    @Test
    fun anUnknownModeIsNone() {
        assertNull(applicationNightMode("sepia"))
        assertNull(applicationNightMode(null))
    }

    @Test
    fun aModeOtherThanTheOneAppliedIsApplied() {
        assertTrue(needsApplicationNightMode(Build.VERSION_CODES.S, UiModeManager.MODE_NIGHT_YES, null))
        assertTrue(
            needsApplicationNightMode(
                Build.VERSION_CODES.S,
                UiModeManager.MODE_NIGHT_YES,
                UiModeManager.MODE_NIGHT_NO,
            ),
        )
    }

    @Test
    fun theModeAppliedLastIsNotAppliedAgain() {
        assertFalse(
            needsApplicationNightMode(
                Build.VERSION_CODES.S,
                UiModeManager.MODE_NIGHT_YES,
                UiModeManager.MODE_NIGHT_YES,
            ),
        )
    }

    @Test
    fun systemsWithoutAnAppNightModeAreLeftAlone() {
        assertFalse(needsApplicationNightMode(Build.VERSION_CODES.R, UiModeManager.MODE_NIGHT_YES, null))
    }
}
