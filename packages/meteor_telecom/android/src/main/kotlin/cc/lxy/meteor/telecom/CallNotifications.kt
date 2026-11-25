package cc.lxy.meteor.telecom

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.graphics.drawable.IconCompat

/** The words of the notifications, which Dart localizes. */
data class CallLabels(
    val ringingChannel: String,
    val ongoingChannel: String,
    val incoming: String,
    val ongoing: String,
    val dialing: String,
    val answer: String,
    val decline: String,
    val hangUp: String,
    val sharing: String,
    val stopSharing: String,
) {
    companion object {
        fun of(map: Map<*, *>?): CallLabels? {
            map ?: return null
            fun text(key: String) = map[key] as? String ?: ""
            return CallLabels(
                ringingChannel = text("ringingChannel"),
                ongoingChannel = text("ongoingChannel"),
                incoming = text("incoming"),
                ongoing = text("ongoing"),
                dialing = text("dialing"),
                answer = text("answer"),
                decline = text("decline"),
                hangUp = text("hangUp"),
                sharing = text("sharing"),
                stopSharing = text("stopSharing"),
            )
        }
    }
}

/** Builds the notification of each call. */
class CallNotifications(private val context: Context) {
    private val manager = context.getSystemService(NotificationManager::class.java)

    fun ringAlert(): RingAlert = ringAlertOf(Build.VERSION.SDK_INT) {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            manager.canUseFullScreenIntent()
    }

    fun ensureChannels(labels: CallLabels) {
        val ringtone = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        val ringing = NotificationChannel(RINGING_CHANNEL, labels.ringingChannel, NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(
                ringtone,
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_NOTIFICATION_RINGTONE)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                    .build(),
            )
            enableVibration(true)
        }
        val ongoing = NotificationChannel(ONGOING_CHANNEL, labels.ongoingChannel, NotificationManager.IMPORTANCE_LOW)
        manager.createNotificationChannels(listOf(ringing, ongoing))
    }

    /**
     * A call style notification needs a foreground service or a full screen
     * intent, or the system drops it; [inService] says whether it is the
     * service's own. A call that shares the screen says so, and has a button
     * that stops that share, [shared] being its token.
     */
    fun build(
        call: CallBook.Call,
        labels: CallLabels,
        avatarPath: String?,
        inService: Boolean,
        shared: String? = null,
    ): Notification {
        ensureChannels(labels)
        val person = Person.Builder()
            .setName(call.name)
            .setImportant(true)
            .apply { avatarOf(avatarPath)?.let(::setIcon) }
            .build()
        return if (call.phase == CallBook.Phase.RINGING) {
            ringing(call, labels, person, inService)
        } else {
            ongoing(call, labels, person, shared)
        }
    }

    private fun ringing(call: CallBook.Call, labels: CallLabels, person: Person, inService: Boolean): Notification {
        val answer = activityIntent(call, ACTION_ANSWER)
        val decline = receiverIntent(call, ACTION_DECLINE)
        val fullScreen = ringAlert() == RingAlert.FULL_SCREEN
        val builder = NotificationCompat.Builder(context, RINGING_CHANNEL)
            .setSmallIcon(smallIcon())
            .setContentTitle(call.name)
            .setContentText(labels.incoming)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setPriority(NotificationCompat.PRIORITY_MAX)
            .setOngoing(true)
            .setAutoCancel(false)
            .setContentIntent(activityIntent(call, ACTION_SHOW_RING))
        if (fullScreen) {
            builder.setFullScreenIntent(activityIntent(call, ACTION_SHOW_RING), true)
        }
        if (inService || fullScreen) {
            builder.setStyle(NotificationCompat.CallStyle.forIncomingCall(person, decline, answer).setIsVideo(call.video))
        } else {
            builder.addAction(0, labels.decline, decline).addAction(0, labels.answer, answer)
        }
        // Covers a process that died while it rang, which nothing ends then.
        call.expiresAtMillis?.let { builder.setTimeoutAfter((it - System.currentTimeMillis()).coerceAtLeast(1)) }
        return builder.build().apply { flags = flags or Notification.FLAG_INSISTENT }
    }

    private fun ongoing(call: CallBook.Call, labels: CallLabels, person: Person, shared: String?): Notification {
        val hangUp = receiverIntent(call, ACTION_HANG_UP)
        val text = when {
            shared != null -> labels.sharing
            call.phase == CallBook.Phase.DIALING -> labels.dialing
            else -> labels.ongoing
        }
        return NotificationCompat.Builder(context, ONGOING_CHANNEL)
            .setSmallIcon(smallIcon())
            .setContentTitle(call.name)
            .setContentText(text)
            .setCategory(NotificationCompat.CATEGORY_CALL)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(activityIntent(call, ACTION_SHOW_CALL))
            .setStyle(NotificationCompat.CallStyle.forOngoingCall(person, hangUp).setIsVideo(call.video))
            .apply {
                if (shared != null) addAction(0, labels.stopSharing, receiverIntent(call, ACTION_STOP_SHARING, shared))
            }
            .build()
    }

    fun post(tag: String, notification: Notification) = manager.notify(tag, RING_NOTIFICATION_ID, notification)

    fun cancel(tag: String) = manager.cancel(tag, RING_NOTIFICATION_ID)

    private fun avatarOf(path: String?): IconCompat? {
        path ?: return null
        val bitmap = BitmapFactory.decodeFile(path) ?: return null
        return IconCompat.createWithBitmap(bitmap)
    }

    private fun smallIcon(): Int {
        val icon = context.resources.getIdentifier("ic_notification", "drawable", context.packageName)
        return if (icon != 0) icon else context.applicationInfo.icon
    }

    /**
     * The whole call goes along, for a process that started anew while the
     * notification stayed up to act on it.
     */
    private fun activityIntent(call: CallBook.Call, action: String): PendingIntent =
        PendingIntent.getActivity(context, requestCode(call, action), showing(context, call, action), PENDING_FLAGS)

    /**
     * [share] goes as the intent's data, which makes the button of each
     * share an intent of its own: extras alone would change under a button
     * the user pressed already.
     */
    private fun receiverIntent(call: CallBook.Call, action: String, share: String? = null): PendingIntent {
        val intent = Intent(context, CallActionReceiver::class.java)
            .setAction(action)
            .setData(share?.let { Uri.fromParts(SHARE_SCHEME, it, null) })
            .putExtras(extrasOf(call))
        return PendingIntent.getBroadcast(context, requestCode(call, action), intent, PENDING_FLAGS)
    }

    private fun requestCode(call: CallBook.Call, action: String) = (call.key.tag + action).hashCode()

    companion object {
        const val RINGING_CHANNEL = "meteor_calls_ringing"
        const val ONGOING_CHANNEL = "meteor_calls_ongoing"
        const val SERVICE_NOTIFICATION_ID = 0x6d63
        private const val RING_NOTIFICATION_ID = 0x6d72
        const val ACTION_ANSWER = "cc.lxy.meteor.telecom.ANSWER"
        const val ACTION_SHOW_RING = "cc.lxy.meteor.telecom.SHOW_RING"
        const val ACTION_SHOW_CALL = "cc.lxy.meteor.telecom.SHOW_CALL"
        const val ACTION_DECLINE = "cc.lxy.meteor.telecom.DECLINE"
        const val ACTION_HANG_UP = "cc.lxy.meteor.telecom.HANG_UP"
        const val ACTION_STOP_SHARING = "cc.lxy.meteor.telecom.STOP_SHARING"
        private const val SHARE_SCHEME = "meteor-screen-share"
        private const val EXTRA_CALL = "cc.lxy.meteor.telecom.CALL."
        private const val PENDING_FLAGS = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE

        fun extrasOf(call: CallBook.Call): Bundle = Bundle().apply {
            for ((name, value) in call.toMap()) {
                when (value) {
                    is String -> putString(EXTRA_CALL + name, value)
                    is Boolean -> putBoolean(EXTRA_CALL + name, value)
                    is Long -> putLong(EXTRA_CALL + name, value)
                }
            }
        }

        /**
         * Shows [call] in the app's main activity, the one the launcher
         * starts, as nothing in between could show over the lock screen.
         *
         * It goes as the launcher's own intent, with what to do with the
         * call as [EXTRA_ACTION]: Android resumes a task as it is, as the
         * launcher's icon should, only for the intent the task was started
         * with, so a task a call started would otherwise get a second main
         * activity from the icon whenever another activity is above it, such
         * as the browser of a sign-in.
         *
         * The activity already running is handed the intent, also when
         * another activity is above it, which closes as if the user had left
         * it. Without that, Android only hands an intent other than the
         * task's own to the activity on top, and otherwise starts a second
         * one with a Flutter engine of its own.
         */
        fun showing(context: Context, call: CallBook.Call, action: String): Intent =
            Intent(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .setComponent(mainActivityOf(context))
                .putExtra(EXTRA_ACTION, action)
                .putExtras(extrasOf(call))
                .addFlags(SHOWING_FLAGS)

        /** What an intent of [showing] asks for. */
        fun actionOf(intent: Intent): String? = intent.getStringExtra(EXTRA_ACTION)

        private const val EXTRA_ACTION = "cc.lxy.meteor.telecom.ACTION"

        private const val SHOWING_FLAGS = Intent.FLAG_ACTIVITY_NEW_TASK or
            Intent.FLAG_ACTIVITY_CLEAR_TOP or
            Intent.FLAG_ACTIVITY_SINGLE_TOP

        private fun mainActivityOf(context: Context): ComponentName? {
            val launcher = Intent(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .setPackage(context.packageName)
            val activity = context.packageManager.resolveActivity(launcher, 0)?.activityInfo ?: return null
            return ComponentName(activity.packageName, activity.name)
        }

        /** The call an intent of a call notification is about. */
        fun callOf(intent: Intent?): CallBook.Call? {
            val extras = intent?.extras ?: return null
            val call = extras.keySet()
                .filter { it.startsWith(EXTRA_CALL) }
                .associate { it.removePrefix(EXTRA_CALL) to extras.get(it) }
            return if (call.isEmpty()) null else callOf(call)
        }

        /** The token of the share a stop sharing intent is about. */
        fun shareOf(intent: Intent): String? = intent.data?.takeIf { it.scheme == SHARE_SCHEME }?.schemeSpecificPart

        /** Handled once: a recreated activity keeps its intent. */
        fun forgetCall(intent: Intent) {
            intent.extras?.keySet()?.filter { it.startsWith(EXTRA_CALL) }?.forEach(intent::removeExtra)
            intent.removeExtra(EXTRA_ACTION)
        }
    }
}
