package cc.lxy.meteor.media

import androidx.camera.core.CameraState
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class ScanProgressTest {
    private val events = mutableListOf<ScanEvent>()
    private val progress = ScanProgress(events::add)
    private val portrait = PreviewOrientation(960, 1280, 1, false)
    private val landscape = PreviewOrientation(1280, 960, 0, false)

    @Test
    fun startsOnceAFrameArrivedAndTheOrientationIsKnown() {
        progress.oriented(portrait)
        assertEquals(emptyList<ScanEvent>(), events)

        progress.frameArrived()
        progress.frameArrived()

        assertEquals(listOf<ScanEvent>(ScanEvent.Started(portrait)), events)
    }

    @Test
    fun aFrameAheadOfTheOrientationWaitsForIt() {
        progress.frameArrived()
        assertEquals(emptyList<ScanEvent>(), events)

        progress.oriented(portrait)

        assertEquals(listOf<ScanEvent>(ScanEvent.Started(portrait)), events)
    }

    @Test
    fun startsAgainWhenTheDisplayTurns() {
        progress.oriented(portrait)
        progress.frameArrived()

        progress.oriented(portrait)
        progress.oriented(landscape)

        assertEquals(listOf<ScanEvent>(ScanEvent.Started(portrait), ScanEvent.Started(landscape)), events)
    }

    @Test
    fun failsOnceAndSaysNothingAfter() {
        progress.cameraState(CameraState.Type.OPENING, CameraState.ERROR_CAMERA_IN_USE)
        progress.cameraState(CameraState.Type.CLOSED, CameraState.ERROR_CAMERA_FATAL_ERROR)
        progress.oriented(portrait)
        progress.frameArrived()

        assertEquals(listOf<ScanEvent>(ScanEvent.Failed(QrCameraProblem.BUSY)), events)
    }

    @Test
    fun aCameraTakenWhilePreviewingFails() {
        progress.oriented(portrait)
        progress.frameArrived()

        progress.cameraState(CameraState.Type.OPENING, CameraState.ERROR_CAMERA_IN_USE)

        assertEquals(
            listOf(ScanEvent.Started(portrait), ScanEvent.Failed(QrCameraProblem.BUSY)),
            events,
        )
    }

    @Test
    fun statesWithoutAnErrorSayNothing() {
        CameraState.Type.values().forEach { progress.cameraState(it, null) }

        assertEquals(emptyList<ScanEvent>(), events)
    }

    @Test
    fun saysNothingOnceClosed() {
        progress.oriented(portrait)
        progress.close()

        progress.frameArrived()
        progress.cameraState(CameraState.Type.CLOSED, CameraState.ERROR_CAMERA_FATAL_ERROR)
        progress.fail(QrCameraProblem.FAILED)

        assertEquals(emptyList<ScanEvent>(), events)
    }

    @Test
    fun cameraErrorsAreToldByTheirCode() {
        val closed = CameraState.Type.CLOSED
        assertEquals(QrCameraProblem.BUSY, QrCameraProblem.of(closed, CameraState.ERROR_CAMERA_IN_USE))
        assertEquals(QrCameraProblem.BUSY, QrCameraProblem.of(closed, CameraState.ERROR_MAX_CAMERAS_IN_USE))
        assertEquals(QrCameraProblem.UNAVAILABLE, QrCameraProblem.of(closed, CameraState.ERROR_CAMERA_DISABLED))
        assertEquals(QrCameraProblem.FAILED, QrCameraProblem.of(closed, CameraState.ERROR_CAMERA_FATAL_ERROR))
        assertEquals(QrCameraProblem.FAILED, QrCameraProblem.of(closed, CameraState.ERROR_STREAM_CONFIG))
        assertEquals(QrCameraProblem.FAILED, QrCameraProblem.of(closed, CameraState.ERROR_DO_NOT_DISTURB_MODE_ENABLED))
    }

    @Test
    fun anErrorCameraXRecoversFromIsOnlyToldOnceItGaveUp() {
        val recoverable = CameraState.ERROR_OTHER_RECOVERABLE_ERROR
        assertNull(QrCameraProblem.of(CameraState.Type.OPENING, recoverable))
        assertEquals(QrCameraProblem.FAILED, QrCameraProblem.of(CameraState.Type.PENDING_OPEN, recoverable))
        assertEquals(QrCameraProblem.FAILED, QrCameraProblem.of(CameraState.Type.CLOSED, recoverable))
    }
}
