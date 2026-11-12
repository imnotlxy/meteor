package cc.lxy.meteor.files

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.browser.customtabs.CustomTabsIntent

/** What [BrowserSignInActivity] does each time it comes to the front. */
internal sealed interface SignInStep {
    data object OpenBrowser : SignInStep

    data class ComeBack(val callback: String) : SignInStep

    data object GiveUp : SignInStep
}

/**
 * [callback] is the address the browser came back to, if this is it coming
 * back, and [closing] is set when the app ends the sign-in itself.
 */
internal fun nextSignInStep(
    callback: String?,
    browserOpened: Boolean,
    closing: Boolean = false,
): SignInStep = when {
    closing -> SignInStep.GiveUp
    callback != null -> SignInStep.ComeBack(callback)
    browserOpened -> SignInStep.GiveUp
    else -> SignInStep.OpenBrowser
}

/**
 * Stays under the browser for the length of a sign-in, as RFC 8252 asks for
 * an external user agent: a Custom Tab of the default browser, or the browser
 * itself if it has none.
 *
 * A sign-in page that ends by redirecting to Meteor's own scheme reaches
 * [BrowserSignInRedirectActivity], which passes it on to this one. One that
 * ends at an address the app listens on itself is closed by the app once the
 * page got there. Coming to the front any other way means the user closed
 * the tab or returned from the browser, which no callback of a browser tells
 * reliably.
 */
class BrowserSignInActivity : Activity() {
    private var browserOpened = false

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        browserOpened = savedInstanceState?.getBoolean(BROWSER_OPENED) ?: false
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putBoolean(BROWSER_OPENED, browserOpened)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        val callback = intent.getStringExtra(EXTRA_CALLBACK)
        val closing = intent.getBooleanExtra(EXTRA_CLOSE, false)
        when (val step = nextSignInStep(callback, browserOpened, closing)) {
            SignInStep.OpenBrowser -> openBrowser()
            is SignInStep.ComeBack -> {
                setResult(RESULT_OK, Intent().apply { data = Uri.parse(step.callback) })
                finish()
            }
            SignInStep.GiveUp -> {
                setResult(RESULT_CANCELED)
                finish()
            }
        }
    }

    private fun openBrowser() {
        val url = intent.getStringExtra(EXTRA_URL)
        if (url == null || !BrowserSignIn.isWebAddress(url)) {
            setResult(RESULT_CANCELED)
            finish()
            return
        }
        val tab = CustomTabsIntent.Builder()
            .setShowTitle(true)
            .setShareState(CustomTabsIntent.SHARE_STATE_OFF)
            .build()
        try {
            tab.launchUrl(this, Uri.parse(url))
            browserOpened = true
        } catch (_: ActivityNotFoundException) {
            setResult(RESULT_NO_BROWSER)
            finish()
        }
    }

    internal companion object {
        const val EXTRA_URL = "cc.lxy.meteor.files.browser_sign_in.url"
        const val EXTRA_CALLBACK = "cc.lxy.meteor.files.browser_sign_in.callback"
        const val EXTRA_CLOSE = "cc.lxy.meteor.files.browser_sign_in.close"
        const val RESULT_NO_BROWSER = RESULT_FIRST_USER
        private const val BROWSER_OPENED = "cc.lxy.meteor.files.browser_sign_in.opened"
    }
}
