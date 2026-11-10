package cc.lxy.meteor.telecom

import android.content.Context
import android.hardware.display.DisplayManager
import android.os.Handler
import android.os.Looper

/**
 * Tells when the capture of a shared screen is [over] without the app having
 * stopped it, by what becomes of the capture's display.
 */
class CaptureWatch(context: Context, private val over: () -> Unit) : DisplayManager.DisplayListener {
    private val displays = context.getSystemService(DisplayManager::class.java)
    private val captured = CapturedDisplay()

    fun start() = displays.registerDisplayListener(this, Handler(Looper.getMainLooper()))

    fun stop() = displays.unregisterDisplayListener(this)

    override fun onDisplayAdded(displayId: Int) = captured.added(displayId, displays.getDisplay(displayId)?.name)

    override fun onDisplayRemoved(displayId: Int) = changed(displayId)

    override fun onDisplayChanged(displayId: Int) = changed(displayId)

    private fun changed(displayId: Int) {
        if (captured.over(displayId, displays.getDisplay(displayId)?.state)) over()
    }
}
