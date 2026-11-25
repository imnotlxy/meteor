package cc.lxy.meteor.files

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.net.URI
import java.net.URISyntaxException
import java.net.URLDecoder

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
 * The one address a sign-in page is to come back to: [uri] with the [state]
 * of its attempt in the query.
 */
internal data class ExpectedRedirect(val uri: String, val state: String) {
    /**
     * Any app can send anything to the activity the scheme is claimed for,
     * so only a view of exactly this address, for exactly this attempt, is
     * the page coming back. An empty fragment says nothing, and addresses
     * do come back ending in one.
     */
    fun isMetBy(action: String?, address: String?): Boolean {
        if (action != Intent.ACTION_VIEW || address == null) {
            return false
        }
        val expected = parsed(uri) ?: return false
        val actual = parsed(address) ?: return false
        return actual.scheme == expected.scheme &&
            actual.rawAuthority == expected.rawAuthority &&
            actual.rawPath == expected.rawPath &&
            actual.rawFragment.isNullOrEmpty() &&
            statesIn(actual.rawQuery) == listOf(state)
    }

    private companion object {
        fun parsed(address: String): URI? = try {
            URI(address).takeIf { it.scheme != null && !it.isOpaque }
        } catch (_: URISyntaxException) {
            null
        }

        fun statesIn(query: String?): List<String> = query.orEmpty().split('&').mapNotNull {
            val name = it.substringBefore('=')
            val value = it.substringAfter('=', "")
            if (name != "state") {
                null
            } else {
                try {
                    URLDecoder.decode(value, "UTF-8")
                } catch (_: IllegalArgumentException) {
                    null
                }
            }
        }
    }
}

/**
 * The scheme the manifest claims for [BrowserSignInRedirectActivity], which
 * its meta-data names: the app's build chooses it, so that another build on
 * the same device claims one of its own.
 */
internal fun signInScheme(context: Context): String? {
    val activity = ComponentName(context, BrowserSignInRedirectActivity::class.java)
    val info = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        context.packageManager.getActivityInfo(
            activity,
            PackageManager.ComponentInfoFlags.of(PackageManager.GET_META_DATA.toLong()),
        )
    } else {
        @Suppress("DEPRECATION")
        context.packageManager.getActivityInfo(activity, PackageManager.GET_META_DATA)
    }
    return info.metaData?.getString("cc.lxy.meteor.files.SIGN_IN_SCHEME")
}

/** How the page of a sign-in gets back to the app. */
internal sealed interface SignInWayBack {
    /** By a redirect to the app's scheme, which only [expected] is. */
    data class ToScheme(val expected: ExpectedRedirect) : SignInWayBack

    /**
     * To an address the app listens on, which it can only do while it runs:
     * [notice] is what the user sees of it being kept running.
     */
    data class ToTheApp(val notice: SignInNotice) : SignInWayBack
}

/** Null for arguments that are neither one way nor the other. */
internal fun wayBackOf(
    callbackUri: String?,
    callbackState: String?,
    noticeChannel: String?,
    noticeTitle: String?,
): SignInWayBack? = when {
    callbackUri != null && callbackState != null ->
        SignInWayBack.ToScheme(ExpectedRedirect(callbackUri, callbackState))
    callbackUri == null && callbackState == null && noticeChannel != null && noticeTitle != null ->
        SignInWayBack.ToTheApp(SignInNotice(noticeChannel, noticeTitle))
    else -> null
}

/** What became of an address [BrowserSignInRedirectActivity] was started with. */
internal enum class RedirectFate {
    /** It is the one the waiting sign-in expected, which now has it. */
    TAKEN,

    /** A sign-in is open that it is not for, or that already has its own. */
    DROPPED,

    /** No sign-in is open in this process. */
    NOBODY_WAITS,
}

/**
 * What the open sign-in waits for. A redirect is taken once: one that does
 * not match and one that comes again both leave the sign-in as it is.
 */
internal class RedirectWait {
    private var isOpen = false
    private var expected: ExpectedRedirect? = null

    /** [expected] is null for a page that comes back some other way. */
    fun open(expected: ExpectedRedirect?) {
        isOpen = true
        this.expected = expected
    }

    fun close() {
        isOpen = false
        expected = null
    }

    fun take(action: String?, address: String?): RedirectFate = when {
        !isOpen -> RedirectFate.NOBODY_WAITS
        expected?.isMetBy(action, address) == true -> {
            expected = null
            RedirectFate.TAKEN
        }
        else -> RedirectFate.DROPPED
    }
}

/**
 * Opens sign-in pages in the browser for the `cc.lxy.meteor/browser_sign_in`
 * channel, through [BrowserSignInActivity], and answers with the address the
 * page came back to, or null when the user closed it or `close` did.
 *
 * [BrowserSignInRedirectActivity] offers what it was started with to the one
 * waiting in this process through [takeRedirect]. A page that names no
 * address to come back to under the app's scheme comes back to one the app
 * listens on, for which [BrowserSignInService] keeps the process running.
 */
internal class BrowserSignIn : MethodChannel.MethodCallHandler {
    /** What `scheme` answers, [signInScheme]. */
    var scheme: String? = null
    private var activity: Activity? = null
    private var pending: MethodChannel.Result? = null
    private val redirectWait = RedirectWait()
    private var keptRunning: Context? = null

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
                val arguments = call.arguments as? Map<*, *>
                val url = arguments?.get("url") as? String
                val callbackUri = arguments?.get("callbackUri") as? String
                val callbackState = arguments?.get("callbackState") as? String
                val noticeChannel = arguments?.get("noticeChannel") as? String
                val noticeTitle = arguments?.get("noticeTitle") as? String
                val way = wayBackOf(callbackUri, callbackState, noticeChannel, noticeTitle)
                if (url == null || !isWebAddress(url)) {
                    result.error(FAILED, "Expected an http or https address", null)
                } else if (way == null) {
                    result.error(
                        FAILED,
                        "Expected a callback address with its state, or a notice to wait under",
                        null,
                    )
                } else {
                    open(url, way, result)
                }
            }
            "close" -> {
                close()
                result.success(null)
            }
            "scheme" -> result.success(scheme)
            else -> result.notImplemented()
        }
    }

    private fun open(url: String, way: SignInWayBack, result: MethodChannel.Result) {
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
        when (way) {
            is SignInWayBack.ToScheme -> redirectWait.open(way.expected)
            is SignInWayBack.ToTheApp -> {
                redirectWait.open(expected = null)
                val context = activity.applicationContext
                BrowserSignInService.start(context, way.notice, taskResumption(activity))
                keptRunning = context
            }
        }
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
        redirectWait.close()
        keptRunning?.let(BrowserSignInService::stop)
        keptRunning = null
        if (waiting === this) {
            waiting = null
        }
    }

    private fun take(action: String?, address: String?): RedirectFate {
        val fate = redirectWait.take(action, address)
        if (fate == RedirectFate.TAKEN) {
            reach { putExtra(BrowserSignInActivity.EXTRA_CALLBACK, address) }
        }
        return fate
    }

    /** Ends the open sign-in as if the user had closed its page. */
    private fun close() {
        if (pending != null) {
            reach { putExtra(BrowserSignInActivity.EXTRA_CLOSE, true) }
        }
    }

    /**
     * Starting it again from the activity it was opened from reaches the
     * instance under the browser, wherever the browser put the redirect, and
     * closes a tab that sits on top of it.
     */
    private fun reach(extras: Intent.() -> Unit) {
        val activity = activity ?: return
        activity.startActivity(
            Intent(activity, BrowserSignInActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                extras()
            },
        )
    }

    companion object {
        /** Only ever touched on the main thread. */
        private var waiting: BrowserSignIn? = null

        fun takeRedirect(action: String?, address: String?): RedirectFate =
            waiting?.take(action, address) ?: RedirectFate.NOBODY_WAITS

        const val REQUEST_CODE = 0x4d46
        private const val FAILED = "sign_in_failed"
        private const val IN_PROGRESS = "sign_in_in_progress"
        private const val NO_BROWSER = "no_browser"

        fun isWebAddress(url: String): Boolean =
            url.startsWith("https://") || url.startsWith("http://")
    }
}
