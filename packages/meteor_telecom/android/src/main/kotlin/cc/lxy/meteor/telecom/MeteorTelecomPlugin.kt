package cc.lxy.meteor.telecom

import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry

/**
 * The `cc.lxy.meteor/telecom` channel of one engine: the app's, or the one a
 * push started. All of them report to the process's [Calls].
 */
class MeteorTelecomPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware,
    PluginRegistry.NewIntentListener,
    CallEngine {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: Activity? = null
    private var binding: ActivityPluginBinding? = null
    private var resumed = false
    private val consent = ScreenConsent()
    private val main = Handler(Looper.getMainLooper())

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        Calls.init(binding.applicationContext)
        Calls.attach(this)
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        Calls.detach(this)
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun send(method: String, arguments: Any?) {
        channel?.invokeMethod(method, arguments)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        val arguments = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
        val key = keyOf(arguments)
        val labels = CallLabels.of(arguments["labels"] as? Map<*, *>)
        val avatarPath = arguments["avatarPath"] as? String
        when (call.method) {
            "ring" -> {
                val ringing = callOf(arguments) ?: return result.success(false)
                result.success(Calls.ring(ringing, labels, avatarPath, claimOf(arguments)))
            }
            "dial" -> {
                val dialing = callOf(arguments) ?: return result.success(false)
                Calls.dial(dialing, labels, avatarPath, this) { result.success(it) }
                activity?.let(::takeVolumeKeys)
            }
            "answer" -> {
                val answering = callOf(arguments) ?: return result.success(false)
                Calls.answer(answering, labels, avatarPath, this) { result.success(it) }
                activity?.let(::takeVolumeKeys)
            }
            "activate" -> {
                key?.let(Calls::activate)
                result.success(null)
            }
            "setVideo" -> {
                key?.let { Calls.setVideo(it, arguments["video"] == true) }
                result.success(null)
            }
            "permissionsChanged" -> {
                Calls.permissionsChanged()
                result.success(null)
            }
            "route" -> {
                val id = arguments["routeId"] as? String
                if (key != null && id != null) Calls.route(key, id)
                result.success(null)
            }
            "end" -> {
                key?.let { Calls.end(it, CallEnd.named(arguments["end"] as? String)) }
                result.success(null)
            }
            "ringStopped" -> {
                val eventId = arguments["eventId"] as? String
                if (key != null && eventId != null) {
                    Calls.ringStopped(key, eventId, CallEnd.named(arguments["end"] as? String))
                }
                result.success(null)
            }
            "release" -> {
                val eventId = arguments["eventId"] as? String
                if (key != null && eventId != null) Calls.release(key, eventId, claimOf(arguments))
                result.success(null)
            }
            "startScreenConsent" -> result.success(consent.begin(shareOf(call), resumed))
            "startScreenShare" -> result.success(Calls.startScreenShare(this, shareOf(call)))
            "stopScreenShare" -> {
                Calls.stopScreenShare(this, shareOf(call))
                result.success(null)
            }
            "pendingAnswer" -> result.success(Calls.pendingAnswer()?.toMap())
            "abandonAnswer" -> {
                key?.let(Calls::answerAbandoned)
                result.success(null)
            }
            "setDeclineHandler" -> {
                val handle = (arguments["handle"] as? Number)?.toLong()
                context?.let { if (handle != null) DeclineEngine.setHandler(it, handle) }
                result.success(null)
            }
            "takeDeclines" -> result.success(Calls.takeDeclines().map { it.toMap() })
            "declinesTaken" -> result.success(Calls.declinesTaken())
            "canUseFullScreenIntent" -> result.success(canUseFullScreenIntent())
            "openFullScreenIntentSettings" -> result.success(openFullScreenIntentSettings())
            else -> result.notImplemented()
        }
    }

    private fun shareOf(call: MethodCall) = (call.arguments as? Number)?.toLong() ?: 0

    private fun claimOf(arguments: Map<*, *>) = RingClaim(this, (arguments["claim"] as? Number)?.toLong() ?: 0)

    private fun canUseFullScreenIntent(): Boolean {
        val context = context ?: return true
        return ringAlertOf(Build.VERSION.SDK_INT) {
            context.getSystemService(NotificationManager::class.java).canUseFullScreenIntent()
        } == RingAlert.FULL_SCREEN
    }

    private fun openFullScreenIntentSettings(): Boolean {
        val context = activity ?: context ?: return false
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) return false
        val intent = Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT)
            .setData(Uri.fromParts("package", context.packageName, null))
        if (activity == null) intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return try {
            context.startActivity(intent)
            true
        } catch (_: Exception) {
            false
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        this.binding = binding
        activity = binding.activity
        binding.addOnNewIntentListener(this)
        binding.activity.application.registerActivityLifecycleCallbacks(host)
        if (Calls.inCall) takeVolumeKeys(binding.activity)
        handle(binding.activity.intent)
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        binding?.removeOnNewIntentListener(this)
        activity?.application?.unregisterActivityLifecycleCallbacks(host)
        binding = null
        activity = null
        resumed = false
        screenConsentOver()
    }

    /**
     * Posted, as the answer is: Android hands it to the activity right
     * before resuming it, and WebRTC posts it on from there, so this comes
     * after it.
     */
    private fun screenConsentOver() {
        main.post { consent.over()?.let { send("screenConsentOver", it) } }
    }

    private val host = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityResumed(resumedActivity: Activity) {
            if (resumedActivity !== activity) return
            resumed = true
            screenConsentOver()
        }

        override fun onActivityPaused(pausedActivity: Activity) {
            if (pausedActivity === activity) resumed = false
        }

        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
        override fun onActivityStarted(activity: Activity) {}
        override fun onActivityStopped(activity: Activity) {}
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
        override fun onActivityDestroyed(activity: Activity) {}
    }

    override fun onNewIntent(intent: Intent): Boolean = handle(intent)

    private fun handle(intent: Intent?): Boolean {
        intent ?: return false
        val request = CallNotifications.admit(context ?: return false, intent, Calls::known) ?: return false
        activity?.let(::showOverLockScreen)
        if (request.action == CallNotifications.ACTION_ANSWER) Calls.answeredHere(request.call.key, shown = request.call)
        return true
    }

    /** A ringing or answered call shows on the lock screen, until it ends. */
    private fun showOverLockScreen(activity: Activity) {
        activity.setShowWhenLocked(true)
        activity.setTurnScreenOn(true)
    }

    /**
     * The volume keys are the call's from the moment the user is in it, not
     * only once its sound plays; until then they would turn the media volume.
     */
    private fun takeVolumeKeys(activity: Activity) {
        activity.volumeControlStream = AudioManager.STREAM_VOICE_CALL
    }

    override fun callsOver() {
        activity?.setShowWhenLocked(false)
        activity?.setTurnScreenOn(false)
        activity?.volumeControlStream = AudioManager.USE_DEFAULT_STREAM_TYPE
    }

    companion object {
        const val CHANNEL = "cc.lxy.meteor/telecom"
    }
}
