package cc.lxy.meteor.media

import androidx.camera.core.CameraState

/** Why there is no picture, by the names Dart knows. */
internal enum class QrCameraProblem(val wireName: String) {
    PERMISSION_DENIED("permissionDenied"),
    NO_CAMERA("noCamera"),
    BUSY("busy"),
    UNAVAILABLE("unavailable"),
    FAILED("failed");

    companion object {
        /**
         * What a camera's state means for the scanner, null while there is
         * nothing to tell the user. CameraX keeps trying to open a camera
         * after an error it can recover from, and stays in OPENING while it
         * does; a camera someone else holds is told right away all the same,
         * as nobody knows when they let go of it.
         */
        fun of(state: CameraState.Type, errorCode: Int?): QrCameraProblem? = when (errorCode) {
            null -> null
            CameraState.ERROR_CAMERA_IN_USE, CameraState.ERROR_MAX_CAMERAS_IN_USE -> BUSY
            CameraState.ERROR_CAMERA_DISABLED -> UNAVAILABLE
            CameraState.ERROR_OTHER_RECOVERABLE_ERROR ->
                if (state == CameraState.Type.OPENING) null else FAILED
            else -> FAILED
        }
    }
}
