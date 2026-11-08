package cc.lxy.meteor.telecom

import android.content.Context
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.view.FlutterCallbackInformation

/**
 * An engine of its own that takes the user's declines to Rust when no engine
 * of the process can: the notification outlived the process that rang the
 * call. It runs the Dart function the app named, which takes the declines
 * from [Calls] until there are none left.
 */
class DeclineEngine private constructor(private val engine: FlutterEngine) {
    fun finish() = engine.destroy()

    companion object {
        private const val PREFERENCES = "cc.lxy.meteor.telecom"
        private const val HANDLER = "declineHandler"

        fun setHandler(context: Context, handle: Long) {
            context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).edit().putLong(HANDLER, handle).apply()
        }

        /** Nothing starts if the app never named its function. */
        fun start(context: Context): DeclineEngine? {
            val handle = context.getSharedPreferences(PREFERENCES, Context.MODE_PRIVATE).getLong(HANDLER, 0)
            if (handle == 0L) return null
            // The lookup is native, so the engine's library has to be loaded first.
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(context)
            loader.ensureInitializationComplete(context, null)
            val callback = FlutterCallbackInformation.lookupCallbackInformation(handle) ?: return null
            val engine = FlutterEngine(context)
            engine.dartExecutor.executeDartCallback(
                DartExecutor.DartCallback(context.assets, loader.findAppBundlePath(), callback),
            )
            return DeclineEngine(engine)
        }
    }
}
