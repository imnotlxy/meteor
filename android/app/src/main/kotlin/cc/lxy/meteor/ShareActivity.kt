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
 * one already running. Forwarded as a new task, the share instead reaches
 * the running activity through `onNewIntent`, or starts it like a launch.
 */
class ShareActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val forwarded = Intent(intent).apply {
            setClass(this@ShareActivity, MainActivity::class.java)
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_GRANT_READ_URI_PERMISSION
        }
        try {
            startActivity(forwarded)
        } catch (error: SecurityException) {
            // URIs the sender gave no access to cannot be passed on, and could
            // not be read anyway; what it shared as text still can.
            startActivity(
                forwarded.apply {
                    clipData = null
                    removeExtra(Intent.EXTRA_STREAM)
                    removeFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                },
            )
        }
        finish()
    }
}
