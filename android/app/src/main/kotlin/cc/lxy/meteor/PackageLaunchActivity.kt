package cc.lxy.meteor

import android.app.Activity
import android.os.Bundle

/**
 * What the package's launch intent starts, which is what the notifications
 * of messages and other apps open Meteor with, and what links open. It
 * hands the intent on to [MainActivity] in Meteor's own task, the way
 * [MainLaunch] tells.
 */
class PackageLaunchActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        startActivity(MainLaunch.of(this, intent))
        finish()
    }
}
