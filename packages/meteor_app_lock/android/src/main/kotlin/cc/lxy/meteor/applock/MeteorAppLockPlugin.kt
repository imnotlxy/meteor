package cc.lxy.meteor.applock

import android.app.Activity
import android.app.Application
import android.content.Context
import android.hardware.biometrics.BiometricManager
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.Bundle
import android.os.CancellationSignal
import android.util.TypedValue
import android.view.View
import android.view.ViewGroup
import android.view.WindowManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The `cc.lxy.meteor/app_lock` channel: asks for a fingerprint or face with
 * the system's own prompt, keeps the activity out of the recents thumbnails
 * while the app lock is on, and covers it from when it stops until Flutter
 * has drawn again (see [ContentCover]).
 */
class MeteorAppLockPlugin :
    FlutterPlugin,
    MethodChannel.MethodCallHandler,
    ActivityAware {
    private var channel: MethodChannel? = null
    private var context: Context? = null
    private var activity: Activity? = null
    private var hiddenFromSwitcher = false
    private var prompt: CancellationSignal? = null
    private val cover = ContentCover()
    private var coverView: View? = null

    private val screenWatcher = object : Application.ActivityLifecycleCallbacks {
        override fun onActivityStarted(started: Activity) {
            if (started === activity) cover.cameBack()
        }

        override fun onActivityStopped(stopped: Activity) {
            if (stopped === activity) {
                val covering = cover.leftScreen()
                applyCover()
                if (covering != null) channel?.invokeMethod("covered", covering)
            }
        }

        override fun onActivityCreated(created: Activity, state: Bundle?) = Unit
        override fun onActivityResumed(resumed: Activity) = Unit
        override fun onActivityPaused(paused: Activity) = Unit
        override fun onActivitySaveInstanceState(saved: Activity, state: Bundle) = Unit
        override fun onActivityDestroyed(destroyed: Activity) = Unit
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        context = binding.applicationContext
        channel = MethodChannel(binding.binaryMessenger, CHANNEL).also { it.setMethodCallHandler(this) }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
        context = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding.activity
        binding.activity.application.registerActivityLifecycleCallbacks(screenWatcher)
        // A recreated activity starts without the flags and the cover the one
        // before had.
        applySwitcherPrivacy(binding.activity)
        applyCover()
    }

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) =
        onAttachedToActivity(binding)

    override fun onDetachedFromActivity() {
        prompt?.cancel()
        prompt = null
        activity?.application?.unregisterActivityLifecycleCallbacks(screenWatcher)
        removeCoverView()
        activity = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "biometricKind" -> result.success(if (hasBiometrics()) "biometrics" else null)
            "authenticate" -> authenticate(
                title = call.argument<String>("reason").orEmpty(),
                cancelLabel = call.argument<String>("cancelLabel").orEmpty(),
                result = result,
            )
            "hideFromAppSwitcher" -> {
                hiddenFromSwitcher = call.argument<Boolean>("hidden") == true
                activity?.let(::applySwitcherPrivacy)
                cover.setEnabled(hiddenFromSwitcher)
                applyCover()
                result.success(null)
            }
            "showContent" -> {
                cover.showContent(call.argument<Number>("covering")?.toInt())
                applyCover()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun hasBiometrics(): Boolean {
        val manager = context?.getSystemService(BiometricManager::class.java) ?: return false
        val status = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            manager.canAuthenticate(ALLOWED_BIOMETRICS)
        } else {
            @Suppress("DEPRECATION")
            manager.canAuthenticate()
        }
        return status == BiometricManager.BIOMETRIC_SUCCESS
    }

    private fun authenticate(title: String, cancelLabel: String, result: MethodChannel.Result) {
        val activity = activity
        if (activity == null || !hasBiometrics()) {
            result.success(UNAVAILABLE)
            return
        }
        // The system reports some endings twice, e.g. a cancellation after
        // the negative button, and the channel takes one answer only.
        var answered = false
        fun answer(outcome: String) {
            if (answered) return
            answered = true
            prompt = null
            result.success(outcome)
        }

        val executor = activity.mainExecutor
        val builder = BiometricPrompt.Builder(activity)
            .setTitle(title)
            .setNegativeButton(cancelLabel, executor) { _, _ -> answer(CANCELLED) }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            builder.setAllowedAuthenticators(ALLOWED_BIOMETRICS)
        }
        val signal = CancellationSignal()
        prompt?.cancel()
        prompt = signal
        builder.build().authenticate(
            signal,
            executor,
            object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(
                    authentication: BiometricPrompt.AuthenticationResult,
                ) = answer(SUCCESS)

                override fun onAuthenticationError(code: Int, message: CharSequence?) = answer(
                    when (code) {
                        BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED,
                        BiometricPrompt.BIOMETRIC_ERROR_CANCELED,
                        -> CANCELLED
                        BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT,
                        BiometricPrompt.BIOMETRIC_ERROR_LOCKOUT_PERMANENT,
                        BiometricPrompt.BIOMETRIC_ERROR_TIMEOUT,
                        BiometricPrompt.BIOMETRIC_ERROR_UNABLE_TO_PROCESS,
                        -> FAILED
                        else -> UNAVAILABLE
                    },
                )
            },
        )
    }

    /**
     * From Android 13 the recents screen can be told to leave the thumbnail
     * out, which keeps the user's own screenshots working; before that only
     * FLAG_SECURE keeps content out of it.
     */
    private fun applySwitcherPrivacy(activity: Activity) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            activity.setRecentsScreenshotEnabled(!hiddenFromSwitcher)
        } else if (hiddenFromSwitcher) {
            activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        } else {
            activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
        }
    }

    private fun applyCover() {
        val activity = activity ?: return
        if (!cover.isCovering) {
            removeCoverView()
        } else if (coverView == null) {
            val background = TypedValue()
            activity.theme.resolveAttribute(android.R.attr.colorBackground, background, true)
            coverView = View(activity).apply {
                setBackgroundColor(background.data)
                // Touches must not reach what is under the cover.
                isClickable = true
                activity.addContentView(
                    this,
                    ViewGroup.LayoutParams(
                        ViewGroup.LayoutParams.MATCH_PARENT,
                        ViewGroup.LayoutParams.MATCH_PARENT,
                    ),
                )
            }
        }
    }

    private fun removeCoverView() {
        coverView?.let { (it.parent as? ViewGroup)?.removeView(it) }
        coverView = null
    }

    private companion object {
        const val CHANNEL = "cc.lxy.meteor/app_lock"
        const val SUCCESS = "success"
        const val CANCELLED = "cancelled"
        const val FAILED = "failed"
        const val UNAVAILABLE = "unavailable"
        const val ALLOWED_BIOMETRICS =
            BiometricManager.Authenticators.BIOMETRIC_STRONG or
                BiometricManager.Authenticators.BIOMETRIC_WEAK
    }
}
