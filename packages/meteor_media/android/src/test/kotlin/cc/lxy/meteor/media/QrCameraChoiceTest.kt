package cc.lxy.meteor.media

import androidx.camera.core.CameraSelector.LENS_FACING_BACK
import androidx.camera.core.CameraSelector.LENS_FACING_EXTERNAL
import androidx.camera.core.CameraSelector.LENS_FACING_FRONT
import androidx.camera.core.CameraSelector.LENS_FACING_UNKNOWN
import org.junit.Assert.assertEquals
import org.junit.Test

class QrCameraChoiceTest {
    @Test
    fun theBackCameraComesFirst() {
        assertEquals(
            listOf(QrCameraChoice(1, "back"), QrCameraChoice(0, "front")),
            QrCameraChoice.among(listOf(LENS_FACING_FRONT, LENS_FACING_BACK)),
        )
    }

    @Test
    fun onlyTheMainLensOfASideIsOffered() {
        assertEquals(
            listOf(QrCameraChoice(0, "back"), QrCameraChoice(1, "front")),
            QrCameraChoice.among(
                listOf(LENS_FACING_BACK, LENS_FACING_FRONT, LENS_FACING_BACK, LENS_FACING_BACK, LENS_FACING_FRONT),
            ),
        )
    }

    @Test
    fun everyOtherCameraIsOffered() {
        assertEquals(
            listOf(QrCameraChoice(1, "front"), QrCameraChoice(0, "external 0"), QrCameraChoice(2, "external 2")),
            QrCameraChoice.among(listOf(LENS_FACING_EXTERNAL, LENS_FACING_FRONT, LENS_FACING_UNKNOWN)),
        )
    }

    @Test
    fun noCamerasOfferNone() {
        assertEquals(emptyList<QrCameraChoice>(), QrCameraChoice.among(emptyList()))
    }
}
