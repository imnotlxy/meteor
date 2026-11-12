package cc.lxy.meteor.files

import android.app.Activity
import android.content.Intent
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/** How a sign-in page that [BrowserSignInActivity] opened ended. */
internal sealed interface SignInOutcome {
    /** The page sent the browser back to Meteor's scheme, with [callback]. */
    data class CameBack(val callback: String) : SignInOutcome

    /** The user came back without the page having finished. */
    data object Closed : SignInOutcome

    data object NoBrowser : SignInOutcome
}

internal fun signInOutcome(resultCode: Int, callback: String?): SignInOutcome = when {
    resultCode == BrowserSignInActivity.RESULT_NO_BROWSER -> SignInOutcome.NoBrowser
    resultCode == Activity.RESULT_OK && callback != null -> SignInOutcome.CameBack(callback)
    else -> SignInOutcome.Closed
}

/**
 * Opens sign-in pages in the browser for the `cc.lxy.meteor/browser_sign_in`
 * channel, through [BrowserSignInActivity], and answers with the address the
 * page came back to, or null when the user closed it.
 *
 * [BrowserSignInRedirectActivity] hands the redirect to the one waiting for
 * it in this process through [takeRedirect].
 */
internal class BrowserSignIn : MethodChannel.MethodCallHandler {
    private var activity: Activity? = null
    private var pending: MethodChannel.Result? = null

    // The activity's result is delivered to a recreated activity, so a
    // pending sign-in survives detaching for a configuration change.
    fun attach(activity: Activity) {
        this.activity = activity
    }

    fun detach() {
        activity = null
    }

    /** Without an activity the result never arrives, and Dart would wait forever. */
    fun abandon() {
        val result = pending ?: return
        stopWaiting()
        result.error(FAILED, "The app closed before the sign-in ended", null)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "open" -> {
                val url = (call.arguments as? Map<*, *>)?.get("url") as? String
                if (url == null || !isWebAddress(url)) {
                    result.error(FAILED, "Expected an http or https address", null)
                } else {
                    open(url, result)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun open(url: String, result: MethodChannel.Result) {
        if (pending != null) {
            result.error(IN_PROGRESS, "Another sign-in page is still open", null)
            return
        }
        val activity = activity
        if (activity == null) {
            result.error(FAILED, "No activity to open the sign-in page from", null)
            return
        }
        pending = result
        waiting = this
        val intent = Intent(activity, BrowserSignInActivity::class.java).apply {
            putExtra(BrowserSignInActivity.EXTRA_URL, url)
        }
        try {
            activity.startActivityForResult(intent, REQUEST_CODE)
        } catch (error: Exception) {
            stopWaiting()
            result.error(FAILED, error.message ?: "Could not open the sign-in page", null)
        }
    }

    /** True when the result was the one of a sign-in. */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) {
            return false
        }
        val result = pending ?: return true
        stopWaiting()
        when (val outcome = signInOutcome(resultCode, data?.dataString)) {
            is SignInOutcome.CameBack -> result.success(outcome.callback)
            SignInOutcome.Closed -> result.success(null)
            SignInOutcome.NoBrowser ->
                result.error(NO_BROWSER, "No browser to open the sign-in page", null)
        }
        return true
    }

    private fun stopWaiting() {
        pending = null
        if (waiting === this) {
            waiting = null
        }
    }

    /**
     * Starting it again from the activity it was opened from reaches the
     * instance under the browser, wherever the browser put the redirect, and
     * closes a tab that sits on top of it.
     */
    private fun comeBackWith(callback: String): Boolean {
        val activity = activity
        if (pending == null || activity == null) {
            return false
        }
        activity.startActivity(
            Intent(activity, BrowserSignInActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                putExtra(BrowserSignInActivity.EXTRA_CALLBACK, callback)
            },
        )
        return true
    }

    companion object {
        /** Only ever touched on the main thread. */
        private var waiting: BrowserSignIn? = null

        /** False when no sign-in of this process waits for a redirect. */
        fun takeRedirect(callback: String): Boolean = waiting?.comeBackWith(callback) ?: false

        const val REQUEST_CODE = 0x4d46
        private const val FAILED = "sign_in_failed"
        private const val IN_PROGRESS = "sign_in_in_progress"
        private const val NO_BROWSER = "no_browser"

        fun isWebAddress(url: String): Boolean =
            url.startsWith("https://") || url.startsWith("http://")
    }
}
