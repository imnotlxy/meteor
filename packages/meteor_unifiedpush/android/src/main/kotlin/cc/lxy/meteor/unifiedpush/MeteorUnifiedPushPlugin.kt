package cc.lxy.meteor.unifiedpush

import android.content.Context
import android.content.pm.PackageManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.unifiedpush.android.connector.UnifiedPush

/**
 * The `cc.lxy.meteor/unifiedpush` channel: the distributors on the device,
 * registering with the chosen one through UnifiedPush's connector library,
 * and the endpoint [UnifiedPushReceiver] kept. Its events come on
 * `cc.lxy.meteor/unifiedpush/events`.
 */
class MeteorUnifiedPushPlugin : FlutterPlugin, MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var events: EventChannel? = null
    private var context: Context? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/unifiedpush").also {
            it.setMethodCallHandler(this)
        }
        events = EventChannel(binding.binaryMessenger, "cc.lxy.meteor/unifiedpush/events").also {
            it.setStreamHandler(UnifiedPushEvents)
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        events?.setStreamHandler(null)
        channel = null
        events = null
        context = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val context = context ?: return result.error("detached", null, null)
        val store = UnifiedPushStore(context)
        when (call.method) {
            "distributors" -> result.success(distributors(context))
            "distributor" -> result.success(distributor(context, store))
            "register" -> {
                val distributor = call.arguments as? String
                    ?: return result.error("invalid", "No distributor", null)
                val previous = store.distributor
                if (previous != null && previous != distributor) {
                    // Its token would still be good for what the old one
                    // sends after, which could end or move the new one's.
                    UnifiedPush.unregister(context)
                    store.endpoint = null
                }
                store.distributor = distributor
                store.ended = false
                UnifiedPush.saveDistributor(context, distributor)
                UnifiedPush.register(context, messageForDistributor = "Meteor")
                result.success(null)
            }
            "unregister" -> {
                UnifiedPush.unregister(context)
                store.endpoint = null
                result.success(null)
            }
            "endpoint" -> result.success(store.endpoint)
            "registrationEnded" -> result.success(store.ended)
            "setBackgroundHandler" -> {
                store.backgroundHandler = (call.arguments as Number).toLong()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun distributors(context: Context): List<Map<String, String>> {
        val packages = context.packageManager
        return UnifiedPush.getDistributors(context)
            .filter { it != context.packageName }
            .map { name ->
                val label = try {
                    packages.getApplicationLabel(packages.getApplicationInfo(name, 0)).toString()
                } catch (_: PackageManager.NameNotFoundException) {
                    name
                }
                mapOf("id" to name, "name" to label)
            }
    }

    /**
     * The chosen distributor while it is installed. One that is gone takes
     * its registration along, which the app hears of as an unregistration,
     * as when the distributor ends it.
     */
    private fun distributor(context: Context, store: UnifiedPushStore): String? {
        val chosen = store.distributor ?: return null
        if (chosen in UnifiedPush.getDistributors(context)) {
            return chosen
        }
        store.end()
        UnifiedPushEvents.emit(mapOf("type" to "unregistered"))
        return null
    }
}
