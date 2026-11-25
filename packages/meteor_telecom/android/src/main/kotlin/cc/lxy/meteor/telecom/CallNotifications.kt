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
import android.os.Parcelable
import androidx.annotation.VisibleForTesting
import androidx.core.app.NotificationCompat
import androidx.core.app.Person
import androidx.core.graphics.drawable.IconCompat

/** The words of the notifications, which Dart localizes. */
data class CallLabels(
    val ringingChannel: String,
    val ongoingChannel: String,
    val incoming: String,
    val ongoing: String,
    val ongoingVideo: String,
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
                ongoingVideo = text("ongoingVideo"),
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

/**
 * What an intent of [CallNotifications.showing] asks of the main activity:
 * to show the ringing or ongoing [call], or that the user answered it.
 */
data class CallRequest(val action: String, val call: CallBook.Call) {
    companion object {
        private val ACTIONS = setOf(
            CallNotifications.ACTION_ANSWER,
            CallNotifications.ACTION_SHOW_RING,
            CallNotifications.ACTION_SHOW_CALL,
        )

        /**
         * Only an intent Meteor made asks anything: another app could
         * otherwise light up the lock screen with Meteor, or answer a call
         * for the user.
         */
        fun of(action: String?, call: CallBook.Call?, madeHere: Boolean): CallRequest? {
            if (!madeHere || call == null) return null
            return CallRequest(action?.takeIf { it in ACTIONS } ?: return null, call)
        }
    }

    /**
     * Whether the call is still there to show or answer, [known] being the
     * process's own of it. Meteor's intents outlive their calls: the system
     * keeps the one an activity started with, and starts it with that again
     * after the process died, so a call over by then must not light up the
     * lock screen. Only a ring may come from a notification that outlived the
     * process which rang it, with nothing here knowing of it.
     */
    fun goesOn(known: CallBook.Call?, now: Long = System.currentTimeMillis()): Boolean = when {
        known != null -> true
        action == CallNotifications.ACTION_SHOW_CALL -> false
        else -> !call.rangOut(now)
    }
}

/** What the notification of a call this device is in says. */
fun ongoingTextOf(call: CallBook.Call, labels: CallLabels, sharing: Boolean): String = when {
    sharing -> labels.sharing
    call.phase == CallBook.Phase.DIALING -> labels.dialing
    call.video -> labels.ongoingVideo
    else -> labels.ongoing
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
        val text = ongoingTextOf(call, labels, sharing = shared != null)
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
         *
         * The main activity is exported, for the launcher and for links, so
         * any app may start it with these extras; [originOf] proves that
         * Meteor made the intent.
         */
        fun showing(context: Context, call: CallBook.Call, action: String): Intent =
            Intent(Intent.ACTION_MAIN)
                .addCategory(Intent.CATEGORY_LAUNCHER)
                .setPackage(context.packageName)
                .setComponent(mainActivityOf(context))
                .putExtra(EXTRA_ACTION, action)
                .putExtra(EXTRA_ORIGIN, originOf(context))
                .putExtras(extrasOf(call))
                .addFlags(SHOWING_FLAGS)

        /**
         * What an intent of [showing] asks for, or `null` for any other
         * intent, also one that only looks like it.
         */
        fun requestOf(context: Context, intent: Intent): CallRequest? =
            CallRequest.of(intent.getStringExtra(EXTRA_ACTION), callOf(intent), madeHere(context, intent))

        /**
         * What [intent] asks of the main activity, the first time it is
         * handed over: what [requestOf] tells, for a call that goes on as
         * [known], the process's own calls, tell.
         */
        fun admit(context: Context, intent: Intent, known: (CallKey) -> CallBook.Call?): CallRequest? {
            val request = requestOf(context, intent) ?: return null
            forgetCall(intent)
            return request.takeIf { it.goesOn(known(it.call.key)) }
        }

        /**
         * Whether [intent] carries [originOf]. Android tells a pending intent
         * by the app that made it and what it would send, which no other app
         * can make or read out of one of Meteor's notifications; it outlives
         * the process along with the notification that holds it, so a call
         * answered from there after the process died still proves itself.
         */
        private fun madeHere(context: Context, intent: Intent): Boolean {
            // Untyped, as another app may put anything under the key, which
            // a typed read would throw on below Android 13.
            @Suppress("DEPRECATION")
            val origin = intent.getParcelableExtra<Parcelable>(EXTRA_ORIGIN) as? PendingIntent ?: return false
            return origin == originOf(context, PendingIntent.FLAG_NO_CREATE)
        }

        /**
         * Never sent; only Meteor can hold it. [flags] are
         * [PendingIntent.FLAG_NO_CREATE] to only look it up: without it in
         * the system, no intent can carry it.
         */
        private fun originOf(context: Context, flags: Int = 0): PendingIntent? = PendingIntent.getBroadcast(
            context,
            0,
            Intent(context, CallActionReceiver::class.java).setAction(ACTION_ORIGIN),
            PendingIntent.FLAG_IMMUTABLE or flags,
        )

        private const val EXTRA_ACTION = "cc.lxy.meteor.telecom.ACTION"
        @VisibleForTesting
        internal const val EXTRA_ORIGIN = "cc.lxy.meteor.telecom.ORIGIN"
        private const val ACTION_ORIGIN = "cc.lxy.meteor.telecom.ORIGIN"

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
            intent.removeExtra(EXTRA_ORIGIN)
        }
    }
}
