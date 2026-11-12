package cc.lxy.meteor.files

import android.app.Activity
import android.os.Bundle

/**
 * Where the browser comes back to at the end of a sign-in: the manifest
 * claims Meteor's scheme for this activity, which shows nothing and offers
 * what it was started with to [BrowserSignIn].
 *
 * Being exported, it is started by whoever likes with whatever they like.
 * Only the address the open sign-in expects ends its wait; anything else,
 * such as the redirect of an attempt given up or one that comes twice, goes
 * no further than this activity.
 *
 * The main activity has no task affinity, so no launch mode lets the system
 * find its task for a redirect: a browser that starts the redirect in a new
 * task would get another instance of whatever claimed the scheme. This one
 * is made to be that instance, and to go at once.
 *
 * With no sign-in open at all, as after the system ended the process, it
 * opens the app.
 */
class BrowserSignInRedirectActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (BrowserSignIn.takeRedirect(intent.action, intent.dataString) == RedirectFate.NOBODY_WAITS) {
            packageManager.getLaunchIntentForPackage(packageName)?.let(::startActivity)
        }
        finish()
    }
}
