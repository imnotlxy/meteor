package cc.lxy.meteor

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import org.json.JSONObject

/**
 * Hands the extras of a broadcast to the push handler as FCM hands a data
 * message, in an engine of its own, for devices without Google Play
 * services:
 *
 *     adb shell am broadcast -n cc.lxy.meteor/.DebugPushReceiver \
 *         --es room_id '!room:server' --es event_id '$event' --es meteor_account '<account directory>'
 */
class DebugPushReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        val extras = intent.extras ?: return
        val data = JSONObject()
        for (key in extras.keySet()) data.put(key, extras.getString(key))
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(context.applicationContext)
        loader.ensureInitializationComplete(context.applicationContext, null)
        val engine = FlutterEngine(context.applicationContext)
        engines += engine
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(
                loader.findAppBundlePath(),
                "package:meteor/services/push/debug_push.dart",
                "debugPushMain",
            ),
            listOf(data.toString()),
        )
    }

    companion object {
        /** Kept for as long as the process, as FCM keeps its engine. */
        private val engines = mutableListOf<FlutterEngine>()
    }
}
