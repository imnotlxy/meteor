package cc.lxy.meteor

import android.content.Context
import android.content.Intent
import android.os.Build

/**
 * How everything but the launcher starts [MainActivity]: with the
 * launcher's own intent, carrying the actual one along.
 *
 * Android resumes a task as it is, as the launcher's icon should, only for
 * the intent the task was started with, and otherwise hands an intent only
 * to the activity on top. A task a notification, a share or a link started
 * would get a second [MainActivity] with a Flutter engine of its own from
 * the icon whenever another activity is above it, such as the browser of a
 * sign-in.
 *
 * With [FLAGS], the intent reaches the running activity through
 * `onNewIntent` instead, or starts it like a launch. What was above it
 * closes and answers its activity as if the user had left it, so a sign-in
 * or a file picker it had open ends with nothing.
 */
internal object MainLaunch {
    const val FLAGS = Intent.FLAG_ACTIVITY_NEW_TASK or
        Intent.FLAG_ACTIVITY_CLEAR_TOP or
        Intent.FLAG_ACTIVITY_SINGLE_TOP

    private const val EXTRA_INTENT = "cc.lxy.meteor.launch.intent"

    /**
     * [intent] for [MainActivity]. Its clip goes along on the outside too,
     * where a grant of [Intent.FLAG_GRANT_READ_URI_PERMISSION] reaches it.
     */
    fun of(context: Context, intent: Intent): Intent =
        Intent(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_LAUNCHER)
            .setClass(context, MainActivity::class.java)
            .putExtra(EXTRA_INTENT, Intent(intent).setComponent(null))
            .setFlags(FLAGS)
            .apply { clipData = intent.clipData }

    /** The intent [launch] carries, as the system delivered [launch]. */
    fun unwrap(launch: Intent): Intent {
        val carried = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            launch.getParcelableExtra(EXTRA_INTENT, Intent::class.java)
        } else {
            @Suppress("DEPRECATION")
            launch.getParcelableExtra(EXTRA_INTENT)
        } ?: return launch
        return Intent(carried).apply {
            component = launch.component
            flags = launch.flags
            clipData = launch.clipData
        }
    }
}
