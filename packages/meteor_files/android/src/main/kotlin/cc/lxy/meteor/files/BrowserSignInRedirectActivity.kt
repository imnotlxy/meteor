package cc.lxy.meteor.files

import android.app.Activity
import android.os.Bundle

/**
 * Where the browser comes back to at the end of a sign-in: the manifest
 * claims Meteor's scheme for this activity, which shows nothing and passes
 * the address on to [BrowserSignIn].
 *
 * The main activity has no task affinity, so no launch mode lets the system
 * find its task for a redirect: a browser that starts the redirect in a new
 * task would get another instance of whatever claimed the scheme. This one
 * is made to be that instance, and to go at once.
 *
 * A redirect nobody waits for, as after the system ended the process, opens
 * the app.
 */
class BrowserSignInRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val callback = intent.dataString
        if (callback == null || !BrowserSignIn.takeRedirect(callback)) {
            packageManager.getLaunchIntentForPackage(packageName)?.let(::startActivity)
        }
        finish()
    }
}
