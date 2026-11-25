package cc.lxy.meteor

import android.content.Intent
import android.os.Bundle
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val systemLinks = SystemLinks()
    private val incomingShares by lazy { IncomingShares.of(this) }
    private val appNightMode by lazy { AppNightMode(applicationContext) }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        systemLinks.attach(flutterEngine)
        incomingShares.attach(flutterEngine)
        appNightMode.attach(flutterEngine)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        intent = MainLaunch.unwrap(intent)
        super.onCreate(savedInstanceState)
        // A recreated activity, or one relaunched from Recents, still carries
        // the intent of a link or share that was already handed over; a
        // recreated one gets what was still unhandled from its saved state
        // instead.
        if (savedInstanceState != null) {
            systemLinks.restore(savedInstanceState)
            incomingShares.restore(savedInstanceState)
        } else if (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY == 0) {
            systemLinks.receive(intent)
            incomingShares.receive(intent)
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        systemLinks.save(outState)
        incomingShares.save(outState)
    }

    override fun onNewIntent(launch: Intent) {
        val intent = MainLaunch.unwrap(launch)
        super.onNewIntent(intent)
        systemLinks.receive(intent)
        incomingShares.receive(intent)
    }
}

/**
 * Passes the links Meteor is opened with to Dart on the
 * `cc.lxy.meteor/system_links` channel. Until Dart listens, only the latest
 * link is kept.
 *
 * A link handed to Dart counts as unopened until Dart reports with `kept`
 * which link it still holds, e.g. until the user signs in. That link is saved
 * with the activity's state, so a recreated activity, or a restored process,
 * hands it to its new Dart instance; one that was opened is not saved and so
 * never opens twice.
 */
private class SystemLinks {
    private var channel: MethodChannel? = null
    private var isDartListening = false
    private var pendingLink: String? = null
    private var unopenedLink: String? = null

    fun attach(engine: FlutterEngine) {
        isDartListening = false
        channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "listen" -> {
                        isDartListening = true
                        val link = pendingLink ?: unopenedLink
                        pendingLink = null
                        unopenedLink = link
                        result.success(link)
                    }
                    "kept" -> {
                        unopenedLink = call.arguments as String?
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    fun receive(intent: Intent) {
        if (intent.action != Intent.ACTION_VIEW) {
            return
        }
        deliver(intent.dataString ?: return)
    }

    fun save(outState: Bundle) {
        (pendingLink ?: unopenedLink)?.let { outState.putString(SAVED_LINK, it) }
    }

    fun restore(savedState: Bundle) {
        savedState.getString(SAVED_LINK)?.let(::deliver)
    }

    private fun deliver(link: String) {
        val channel = channel
        if (channel == null || !isDartListening) {
            pendingLink = link
            return
        }
        unopenedLink = link
        channel.invokeMethod("open", link)
    }

    private companion object {
        const val CHANNEL = "cc.lxy.meteor/system_links"
        const val SAVED_LINK = "cc.lxy.meteor.system_links.unopened"
    }
}
