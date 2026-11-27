package cc.lxy.meteor.unifiedpush

import android.app.ActivityManager
import android.app.KeyguardManager
import android.content.Context
import android.util.Log
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.MessagingReceiver
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage

/**
 * Hears the distributor: keeps the endpoint, tells a running app of it, and
 * hands each push to [UnifiedPushJobService], which keeps the process up
 * while the app's background handler shows it. Pushes are dropped while the
 * app is in front, as FCM's are: sync shows those already.
 */
class UnifiedPushReceiver : MessagingReceiver() {
    override fun onNewEndpoint(context: Context, endpoint: PushEndpoint, instance: String) {
        UnifiedPushStore(context).endpoint = endpoint.url
        UnifiedPushEvents.emit(mapOf("type" to "newEndpoint", "endpoint" to endpoint.url))
    }

    override fun onRegistrationFailed(context: Context, reason: FailedReason, instance: String) {
        UnifiedPushEvents.emit(mapOf("type" to "registrationFailed", "reason" to reason.name))
    }

    override fun onUnregistered(context: Context, instance: String) {
        UnifiedPushStore(context).end()
        UnifiedPushEvents.emit(mapOf("type" to "unregistered"))
    }

    override fun onMessage(context: Context, message: PushMessage, instance: String) {
        if (isInFront(context)) {
            return
        }
        if (!UnifiedPushJobService.enqueue(context, message.content)) {
            Log.w(TAG, "A push could not be handed on")
        }
    }

    /** As `firebase_messaging` tells it apart for FCM's pushes. */
    private fun isInFront(context: Context): Boolean {
        val keyguard = context.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (keyguard.isKeyguardLocked) {
            return false
        }
        val state = ActivityManager.RunningAppProcessInfo()
        ActivityManager.getMyMemoryState(state)
        return state.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND
    }

    private companion object {
        const val TAG = "MeteorUnifiedPush"
    }
}
