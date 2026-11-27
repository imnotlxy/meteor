package cc.lxy.meteor.unifiedpush

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel

/** Tells the app's engine, while it listens, what the distributor said. */
internal object UnifiedPushEvents : EventChannel.StreamHandler {
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null

    fun emit(event: Map<String, Any?>) {
        main.post { sink?.success(event) }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
        sink = events
    }

    override fun onCancel(arguments: Any?) {
        sink = null
    }
}
