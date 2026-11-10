package cc.lxy.meteor.media

import androidx.camera.core.CameraState

internal sealed interface ScanEvent {
    data class Started(val orientation: PreviewOrientation) : ScanEvent

    data class Failed(val problem: QrCameraProblem) : ScanEvent
}

/**
 * What one open camera tells Dart, from what CameraX reports: started once
 * a frame arrived and the preview's orientation is known, started again
 * whenever the display turns, and failed once, after which, as after
 * [close], nothing more.
 */
internal class ScanProgress(private val emit: (ScanEvent) -> Unit) {
    private var orientation: PreviewOrientation? = null
    private var hasFrame = false
    private var hasEnded = false

    fun oriented(orientation: PreviewOrientation) {
        if (hasEnded || orientation == this.orientation) {
            return
        }
        this.orientation = orientation
        if (hasFrame) {
            emit(ScanEvent.Started(orientation))
        }
    }

    fun frameArrived() {
        if (hasEnded || hasFrame) {
            return
        }
        hasFrame = true
        orientation?.let { emit(ScanEvent.Started(it)) }
    }

    fun cameraState(state: CameraState.Type, errorCode: Int?) {
        if (hasEnded) {
            return
        }
        QrCameraProblem.of(state, errorCode)?.let(::fail)
    }

    fun fail(problem: QrCameraProblem) {
        if (hasEnded) {
            return
        }
        hasEnded = true
        emit(ScanEvent.Failed(problem))
    }

    fun close() {
        hasEnded = true
    }
}
