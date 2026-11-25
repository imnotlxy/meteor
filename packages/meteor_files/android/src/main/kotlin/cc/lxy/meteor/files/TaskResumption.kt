package cc.lxy.meteor.files

import android.app.Activity
import android.app.ActivityManager
import android.content.Intent
import android.os.Build
import android.os.Bundle

/**
 * An intent that brings the task of [activity] to the front as it is, or
 * null if the system tells nothing of it.
 *
 * A launch into an existing task only resumes it, as the launcher's icon
 * does, when its intent matches the one the task was started with. Any
 * other intent for the main activity, such as the package's launch intent,
 * goes to the activity on top, and when that is another one, as the browser
 * of a sign-in is, a second main activity with a Flutter engine of its own
 * starts above it.
 *
 * Only what tells intents apart stays, as the task may be gone by the time
 * the intent is sent, and then it starts the app anew: a task a share
 * started would otherwise share the same files again.
 */
internal fun taskResumption(activity: Activity): Intent? {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) {
        return null
    }
    val tasks = activity.getSystemService(ActivityManager::class.java)?.appTasks ?: return null
    val base = tasks.firstNotNullOfOrNull { task ->
        val info = try {
            task.taskInfo
        } catch (_: IllegalArgumentException) {
            // The task went away since the list was made.
            null
        }
        info?.takeIf { it.taskId == activity.taskId }?.baseIntent
    } ?: return null
    return Intent(base).apply {
        flags = Intent.FLAG_ACTIVITY_NEW_TASK
        replaceExtras(null as Bundle?)
        clipData = null
    }
}
