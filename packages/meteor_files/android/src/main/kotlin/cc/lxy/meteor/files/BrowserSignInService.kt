package cc.lxy.meteor.files

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.IntentCompat

/** What the notification of [BrowserSignInService] says, in the app's language. */
internal data class SignInNotice(val channel: String, val title: String)

internal fun signInServiceType(sdk: Int): Int =
    if (sdk >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE else 0

/**
 * Keeps the process running while a sign-in page is open that comes back to
 * an address the app listens on.
 *
 * Nothing starts the app for such a page as a redirect to its scheme would.
 * Under the browser the process is at most the previous one, and cached as
 * soon as the user visits a third app, such as the one with their one-time
 * codes. Android freezes cached processes, and a frozen one leaves the
 * browser waiting on the address for as long as the user stays there.
 */
class BrowserSignInService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val channel = intent?.getStringExtra(EXTRA_CHANNEL)
        val title = intent?.getStringExtra(EXTRA_TITLE)
        if (channel == null || title == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        val resumption = IntentCompat.getParcelableExtra(intent, EXTRA_RESUMPTION, Intent::class.java)
        try {
            ServiceCompat.startForeground(
                this,
                NOTIFICATION_ID,
                notification(SignInNotice(channel, title), resumption),
                signInServiceType(Build.VERSION.SDK_INT),
            )
        } catch (_: Exception) {
            // Android allows no foreground service at this moment, and the
            // sign-in goes on for as long as the process is left alone.
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        ServiceCompat.stopForeground(this, ServiceCompat.STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    /** Tapping it brings back what [resumption] does, the sign-in's task as it is. */
    private fun notification(notice: SignInNotice, resumption: Intent?): Notification {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            getSystemService(NotificationManager::class.java).createNotificationChannel(
                NotificationChannel(CHANNEL, notice.channel, NotificationManager.IMPORTANCE_LOW),
            )
        }
        val icon = resources.getIdentifier("ic_notification", "drawable", packageName)
        val builder = NotificationCompat.Builder(this, CHANNEL)
            .setSmallIcon(if (icon != 0) icon else applicationInfo.icon)
            .setContentTitle(notice.title)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setOngoing(true)
            .setShowWhen(false)
        (resumption ?: packageManager.getLaunchIntentForPackage(packageName))?.let {
            builder.setContentIntent(
                PendingIntent.getActivity(this, 0, it, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT),
            )
        }
        return builder.build()
    }

    internal companion object {
        private const val CHANNEL = "browser_sign_in"
        private const val NOTIFICATION_ID = 0x4d46
        private const val EXTRA_CHANNEL = "cc.lxy.meteor.files.browser_sign_in.channel"
        private const val EXTRA_TITLE = "cc.lxy.meteor.files.browser_sign_in.title"
        private const val EXTRA_RESUMPTION = "cc.lxy.meteor.files.browser_sign_in.resumption"

        fun start(context: Context, notice: SignInNotice, resumption: Intent?) {
            context.startService(
                Intent(context, BrowserSignInService::class.java).apply {
                    putExtra(EXTRA_CHANNEL, notice.channel)
                    putExtra(EXTRA_TITLE, notice.title)
                    putExtra(EXTRA_RESUMPTION, resumption)
                },
            )
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, BrowserSignInService::class.java))
        }
    }
}
