package cc.lxy.meteor.media

import androidx.camera.core.CameraSelector

/** One of the device's cameras the scanner offers, by its place in CameraX's list. */
internal data class QrCameraChoice(val index: Int, val name: String) {
    companion object {
        /**
         * Phones list every lens of a side as a camera of its own, the main
         * one first. The scanner offers one facing away, which is the one to
         * aim at a code and so comes first, one facing the user, and every
         * camera plugged in.
         */
        fun among(lensFacings: List<Int>): List<QrCameraChoice> {
            val back = lensFacings.indexOf(CameraSelector.LENS_FACING_BACK)
            val front = lensFacings.indexOf(CameraSelector.LENS_FACING_FRONT)
            val elsewhere = lensFacings.indices.filter {
                lensFacings[it] != CameraSelector.LENS_FACING_BACK &&
                    lensFacings[it] != CameraSelector.LENS_FACING_FRONT
            }
            return buildList {
                if (back >= 0) add(QrCameraChoice(back, "back"))
                if (front >= 0) add(QrCameraChoice(front, "front"))
                elsewhere.forEach { add(QrCameraChoice(it, "external $it")) }
            }
        }
    }
}
