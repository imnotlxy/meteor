package cc.lxy.meteor.media

/**
 * The part of a camera image's luma plane the decoder reads, where the
 * camera wrote it: [offset] bytes into the plane's buffer, rows [stride]
 * bytes apart. The decoder reads codes at any angle, so the plane is handed
 * over as the sensor lies, never turned upright.
 */
internal data class LumaWindow(val offset: Int, val width: Int, val height: Int, val stride: Int) {
    companion object {
        /**
         * The crop of a plane of [capacity] bytes, or null when the plane is
         * not one byte per pixel or does not hold the whole crop. The last
         * row of a plane may end with its last pixel, short of a full stride.
         */
        fun of(
            capacity: Int,
            rowStride: Int,
            pixelStride: Int,
            cropLeft: Int,
            cropTop: Int,
            cropWidth: Int,
            cropHeight: Int,
        ): LumaWindow? {
            if (pixelStride != 1 || cropWidth <= 0 || cropHeight <= 0 || cropLeft < 0 || cropTop < 0) {
                return null
            }
            if (cropLeft.toLong() + cropWidth > rowStride) {
                return null
            }
            val offset = cropTop.toLong() * rowStride + cropLeft
            val end = offset + (cropHeight - 1).toLong() * rowStride + cropWidth
            if (end > capacity) {
                return null
            }
            return LumaWindow(offset.toInt(), cropWidth, cropHeight, rowStride)
        }
    }
}
