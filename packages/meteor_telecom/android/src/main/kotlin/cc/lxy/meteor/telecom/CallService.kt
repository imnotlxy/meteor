package cc.lxy.meteor.telecom

import android.app.Service
import android.content.Intent
import android.os.IBinder

/**
 * Keeps the process, and the call in it, alive while the app is out of
 * sight, as a phone call foreground service that also captures once the
 * call has the microphone or the camera. [Calls] says what it shows.
 */
class CallService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        Calls.serviceStarted(this)
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        Calls.serviceStopped(this)
        super.onDestroy()
    }
}
