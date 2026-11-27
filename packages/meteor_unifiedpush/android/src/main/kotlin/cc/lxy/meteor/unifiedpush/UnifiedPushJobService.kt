package cc.lxy.meteor.unifiedpush

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import android.util.Base64
import android.util.Log

/**
 * Runs one push through the app's background handler, as FCM's own job
 * service does for its pushes: a running job keeps the process from being
 * frozen or ended until the handler is done.
 */
class UnifiedPushJobService : JobService() {
    override fun onStartJob(params: JobParameters): Boolean {
        val encoded = params.extras.getString(EXTRA_CONTENT) ?: return false
        val content = Base64.decode(encoded, Base64.NO_WRAP)
        return UnifiedPushBackgroundEngine.deliver(applicationContext, content) {
            jobFinished(params, false)
        }
    }

    /** The handler goes on regardless; the system only stops waiting. */
    override fun onStopJob(params: JobParameters): Boolean = false

    companion object {
        private const val TAG = "MeteorUnifiedPush"
        private const val EXTRA_CONTENT = "content"

        /**
         * Expedited where the system allows it, so that the push shows at
         * once; a plain job where its quota for those is spent.
         */
        fun enqueue(context: Context, content: ByteArray): Boolean {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            val extras = PersistableBundle().apply {
                putString(EXTRA_CONTENT, Base64.encodeToString(content, Base64.NO_WRAP))
            }
            val component = ComponentName(context, UnifiedPushJobService::class.java)
            val id = UnifiedPushStore(context).nextJobId()
            fun job(expedited: Boolean): JobInfo =
                JobInfo.Builder(id, component)
                    .setExtras(extras)
                    .apply {
                        if (expedited && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            setExpedited(true)
                        } else {
                            setOverrideDeadline(0)
                        }
                    }
                    .build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                try {
                    if (scheduler.schedule(job(expedited = true)) == JobScheduler.RESULT_SUCCESS) {
                        return true
                    }
                } catch (error: IllegalStateException) {
                    Log.i(TAG, "No expedited job for a push: ${error.message}")
                }
            }
            return scheduler.schedule(job(expedited = false)) == JobScheduler.RESULT_SUCCESS
        }
    }
}
