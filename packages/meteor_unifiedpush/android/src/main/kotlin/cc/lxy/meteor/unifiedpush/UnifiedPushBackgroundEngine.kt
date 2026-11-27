package cc.lxy.meteor.unifiedpush

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.view.FlutterCallbackInformation

/**
 * The engine the app's background handler runs in, one for the life of the
 * process as FCM keeps one, started for the first push. Pushes wait until
 * the handler has called `UnifiedPushBackground.listen`, then go to it one by
 * one; each one's `done` runs once the handler is through with it.
 */
internal object UnifiedPushBackgroundEngine {
    private const val TAG = "MeteorUnifiedPush"
    private const val CHANNEL = "cc.lxy.meteor/unifiedpush/background"

    private class Push(val content: ByteArray, val done: () -> Unit)

    private val main = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var starting = false
    private var ready = false

    /** The push the handler has, whose answer the next one waits for. */
    private var handling = false
    private val waiting = ArrayDeque<Push>()

    /** False where there is no handler to run, so the job ends at once. */
    fun deliver(context: Context, content: ByteArray, done: () -> Unit): Boolean {
        val handle = UnifiedPushStore(context).backgroundHandler ?: run {
            Log.w(TAG, "A push came before the app named its background handler")
            return false
        }
        main.post {
            waiting.addLast(Push(content, done))
            if (channel == null && !starting) {
                start(context, handle)
            } else if (ready) {
                sendNext()
            }
        }
        return true
    }

    private fun start(context: Context, handle: Long) {
        starting = true
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(context)
        // Not on the main thread's time: the loader unpacks on a thread of its own.
        loader.ensureInitializationCompleteAsync(context, null, main) {
            starting = false
            run(context, handle)
        }
    }

    private fun run(context: Context, handle: Long) {
        val loader = FlutterInjector.instance().flutterLoader()
        val callback = FlutterCallbackInformation.lookupCallbackInformation(handle)
        if (callback == null) {
            Log.w(TAG, "The background handler is not in this build")
            finishWaiting()
            return
        }
        val engine = FlutterEngine(context)
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                if (call.method == "ready") {
                    ready = true
                    result.success(null)
                    sendNext()
                } else {
                    result.notImplemented()
                }
            }
        }
        engine.dartExecutor.executeDartCallback(
            DartExecutor.DartCallback(context.assets, loader.findAppBundlePath(), callback),
        )
    }

    /**
     * Hands the handler the next push once it is through with the one
     * before, as FCM's handler takes them: the handler expects them one by
     * one.
     */
    private fun sendNext() {
        val channel = channel ?: return
        if (handling) return
        val push = waiting.removeFirstOrNull() ?: return
        handling = true
        fun next() {
            handling = false
            push.done()
            sendNext()
        }
        channel.invokeMethod("message", push.content, object : MethodChannel.Result {
            override fun success(result: Any?) = next()

            override fun error(code: String, message: String?, details: Any?) {
                Log.w(TAG, "The background handler failed: $code $message")
                next()
            }

            override fun notImplemented() = next()
        })
    }

    private fun finishWaiting() {
        while (waiting.isNotEmpty()) {
            waiting.removeFirst().done()
        }
    }
}
