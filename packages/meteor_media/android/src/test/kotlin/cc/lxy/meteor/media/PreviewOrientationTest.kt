package cc.lxy.meteor.media

import org.junit.Assert.assertEquals
import org.junit.Test

class PreviewOrientationTest {
    private fun asTheSensorLies(rotationDegrees: Int, facesUser: Boolean = false) =
        PreviewOrientation.of(
            1280,
            960,
            rotationDegrees,
            displayQuarterTurns = 0,
            facesUser = facesUser,
            textureAppliesCameraTransform = false,
        )

    /** What CameraX reports for a sensor mounted [sensorDegrees] off the device's upright. */
    private fun transformed(sensorDegrees: Int, displayQuarterTurns: Int, facesUser: Boolean) =
        PreviewOrientation.of(
            1280,
            960,
            rotationDegrees = if (facesUser) {
                sensorDegrees + displayQuarterTurns * 90
            } else {
                sensorDegrees - displayQuarterTurns * 90
            },
            displayQuarterTurns = displayQuarterTurns,
            facesUser = facesUser,
            textureAppliesCameraTransform = true,
        )

    @Test
    fun anUprightBufferKeepsItsSize() {
        assertEquals(
            PreviewOrientation(width = 1280, height = 960, quarterTurns = 0, mirrored = false),
            asTheSensorLies(0),
        )
    }

    @Test
    fun aSidewaysBufferIsTurnedAndSwapsItsSides() {
        assertEquals(PreviewOrientation(960, 1280, 1, false), asTheSensorLies(90))
        assertEquals(PreviewOrientation(960, 1280, 3, false), asTheSensorLies(270))
    }

    @Test
    fun anUpsideDownBufferIsTurnedTwice() {
        assertEquals(PreviewOrientation(1280, 960, 2, false), asTheSensorLies(180))
    }

    @Test
    fun turnsWrapAroundAFullCircle() {
        assertEquals(PreviewOrientation(960, 1280, 1, false), asTheSensorLies(450))
        assertEquals(PreviewOrientation(960, 1280, 3, false), asTheSensorLies(-90))
    }

    @Test
    fun aCameraFacingTheUserIsMirrored() {
        assertEquals(PreviewOrientation(960, 1280, 3, true), asTheSensorLies(270, facesUser = true))
    }

    @Test
    fun aTextureTheCameraTurnedIsNotTurnedAgainInPortrait() {
        assertEquals(PreviewOrientation(960, 1280, 0, false), transformed(90, displayQuarterTurns = 0, facesUser = false))
        assertEquals(PreviewOrientation(960, 1280, 0, false), transformed(270, displayQuarterTurns = 0, facesUser = true))
    }

    @Test
    fun aTextureTheCameraTurnedFollowsOnlyTheDisplay() {
        for (facesUser in listOf(false, true)) {
            val sensorDegrees = if (facesUser) 270 else 90
            assertEquals(
                PreviewOrientation(1280, 960, 3, false),
                transformed(sensorDegrees, displayQuarterTurns = 1, facesUser = facesUser),
            )
            assertEquals(
                PreviewOrientation(960, 1280, 2, false),
                transformed(sensorDegrees, displayQuarterTurns = 2, facesUser = facesUser),
            )
            assertEquals(
                PreviewOrientation(1280, 960, 1, false),
                transformed(sensorDegrees, displayQuarterTurns = 3, facesUser = facesUser),
            )
        }
    }

    @Test
    fun aTextureTheCameraMirroredIsNotMirroredAgain() {
        assertEquals(false, transformed(270, displayQuarterTurns = 0, facesUser = true).mirrored)
        assertEquals(false, transformed(270, displayQuarterTurns = 1, facesUser = true).mirrored)
    }
}
