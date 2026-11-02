package cc.lxy.meteor

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val systemLinks = SystemLinks()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        systemLinks.attach(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity, or one relaunched from Recents, still carries
        // the intent of a link that was already opened.
        if (savedInstanceState == null &&
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0
        ) {
            systemLinks.receive(intent)
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        systemLinks.receive(intent)
    }
}

/**
 * Passes the links Meteor is opened with to Dart on the
 * `cc.lxy.meteor/system_links` channel. Until Dart listens, only the latest
 * link is kept.
 */
private class SystemLinks {
    private var channel: MethodChannel? = null
    private var isDartListening = false
    private var pendingLink: String? = null

    fun attach(engine: FlutterEngine) {
        isDartListening = false
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                if (call.method == "listen") {
                    isDartListening = true
                    result.success(pendingLink)
                    pendingLink = null
                } else {
                    result.notImplemented()
                }
            }
        }
    }

    fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_VIEW) {
            return
        }
        val link = intent.dataString ?: return
        val channel = channel
        if (channel == null || !isDartListening) {
            pendingLink = link
            return
        }
        channel.invokeMethod("open", link)
    }

    private companion object {
        const val CHANNEL = "cc.lxy.meteor/system_links"
    }
}
