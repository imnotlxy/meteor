package cc.lxy.meteor.telecom

import android.content.Context
import android.os.PowerManager

/**
 * Turns the screen off while the phone is at the user's ear, as long as it
 * is held, so that the cheek presses nothing during a call at the earpiece.
 */
class ProximityLock private constructor(private val lock: PowerManager.WakeLock) {
    fun hold(wanted: Boolean) {
        if (wanted == lock.isHeld) return
        if (wanted) lock.acquire() else lock.release()
    }

    companion object {
        /** `null` on devices that cannot tell what is near them. */
        fun of(context: Context): ProximityLock? {
            val power = context.getSystemService(PowerManager::class.java) ?: return null
            val level = PowerManager.PROXIMITY_SCREEN_OFF_WAKE_LOCK
            if (!power.isWakeLockLevelSupported(level)) return null
            return ProximityLock(power.newWakeLock(level, "meteor:call").apply { setReferenceCounted(false) })
        }
    }
}
