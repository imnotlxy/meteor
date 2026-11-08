package cc.lxy.meteor.telecom

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/** The decline and hang up buttons of the call notifications. */
class CallActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val call = CallNotifications.callOf(intent) ?: return
        Calls.init(context)
        when (intent.action) {
            CallNotifications.ACTION_DECLINE -> Calls.declinedHere(call.key, shown = call)
            CallNotifications.ACTION_HANG_UP -> Calls.hungUpHere(call.key)
        }
    }
}
