package cc.lxy.meteor.media

/**
 * How Dart lays out the preview texture: the picture's size once upright,
 * the clockwise quarter turns that make the texture upright on the display
 * as it is turned now, and whether to mirror it afterwards, as a camera
 * facing the user is expected to.
 */
internal data class PreviewOrientation(
    val width: Int,
    val height: Int,
    val quarterTurns: Int,
    val mirrored: Boolean,
) {
    companion object {
        /**
         * [rotationDegrees] is the clockwise turn that makes the buffer
         * upright on a display turned [displayQuarterTurns] from how the
         * device is built.
         *
         * A texture that does not apply the camera's transform holds the
         * buffer as the sensor lies. One that does already shows it as the
         * camera means it for a display that is not turned, upright and,
         * facing the user, mirrored, so only the display's own turn is left
         * to undo.
         */
        fun of(
            bufferWidth: Int,
            bufferHeight: Int,
            rotationDegrees: Int,
            displayQuarterTurns: Int,
            facesUser: Boolean,
            textureAppliesCameraTransform: Boolean,
        ): PreviewOrientation {
            val bufferQuarterTurns = Math.floorMod(rotationDegrees, 360) / 90
            val isSideways = bufferQuarterTurns % 2 == 1
            return PreviewOrientation(
                width = if (isSideways) bufferHeight else bufferWidth,
                height = if (isSideways) bufferWidth else bufferHeight,
                quarterTurns = if (textureAppliesCameraTransform) {
                    Math.floorMod(-displayQuarterTurns, 4)
                } else {
                    bufferQuarterTurns
                },
                mirrored = facesUser && !textureAppliesCameraTransform,
            )
        }
    }
}
