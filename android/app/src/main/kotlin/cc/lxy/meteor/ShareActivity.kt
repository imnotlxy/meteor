package cc.lxy.meteor

import android.app.Activity
import android.content.Intent
import android.os.Bundle

/**
 * Receives what other apps share and hands it to [MainActivity] in Meteor's
 * own task.
 *
 * The system starts a share target in the sender's task, where a
 * [MainActivity] of its own would run a second Flutter engine beside the
 * one already running. Forwarded the way [MainLaunch] tells, the share
 * instead reaches the running activity through `onNewIntent`, or starts it
 * like a launch.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        try {
            startActivity(MainLaunch.of(this, intent).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
        } catch (_: SecurityException) {
            // URIs the sender gave no access to cannot be passed on, and could
            // not be read anyway; what it shared as text still can.
            val text = Intent(intent).apply {
                clipData = null
                removeExtra(Intent.EXTRA_STREAM)
            }
            startActivity(MainLaunch.of(this, text))
        }
        finish()
    }
}
