package cc.lxy.meteor.telecom

import android.Manifest
import android.app.Activity
import android.app.Application
import android.app.Notification
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Bundle
import java.util.UUID
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

typealias CallKey = CallBook.Key
typealias RingClaim = CallBook.Claim<CallEngine>

/** An engine of the process that tells Dart of what happens to calls. */
interface CallEngine {
    fun send(method: String, arguments: Any?)

    /** The process has no call left. */
    fun callsOver() {}
}

/**
 * The calls of the process, whichever engine reports them: the app's, or
 * one a push started. Runs on the main thread.
 */
object Calls : TelecomEvents {
    private lateinit var app: Context
    private lateinit var notifications: CallNotifications
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private var telecomManager: CallsManager? = null

    private val book = CallBook<CallEngine>()
    private val telecom = HashMap<CallKey, TelecomCall>()
    private val labels = HashMap<CallKey, CallLabels>()
    private val avatars = HashMap<CallKey, String>()
    private val engines = LinkedHashSet<CallEngine>()

    /** Where each call may play and does, as Telecom last told. */
    private val routes = HashMap<CallKey, Routes>()
    private var proximity: ProximityLock? = null

    /** The ringing call the user answered from its notification. */
    private var pendingAnswer: CallBook.Call? = null

    /**
     * Calls the user declined from a notification that outlived the process
     * which rang them, for the engine started to take them to Rust.
     */
    private val pendingDeclines = ArrayDeque<CallBook.Call>()
    private var declineEngine: DeclineEngine? = null

    private var startedActivities = 0
    private var service: CallService? = null
    private var serviceRequested = false
    private var heldTypes = 0
    private var shownInService: CallBook.Call? = null
    private var lastPrimary: CallBook.Call? = null

    /** Those of the call last told of, which [lastPrimary] is shown with once its own are forgotten. */
    private var lastLabels: CallLabels? = null

    /** The screen share the service holds the screen for, and what watches its capture. */
    private val shares = ShareRounds<CallEngine>(UUID.randomUUID().toString())
    private var captureWatch: CaptureWatch? = null

    fun init(context: Context) {
        if (::app.isInitialized) return
        app = context.applicationContext
        notifications = CallNotifications(app)
        proximity = ProximityLock.of(app)
        telecomManager = try {
            CallsManager(app).apply {
                registerAppWithTelecom(
                    CallsManager.CAPABILITY_BASELINE or CallsManager.CAPABILITY_SUPPORTS_VIDEO_CALLING,
                )
            }
        } catch (_: Exception) {
            // Without Telecom the calls still get their service and notification.
            null
        }
        (app as? Application)?.registerActivityLifecycleCallbacks(Visibility)
    }

    fun attach(engine: CallEngine) {
        engines += engine
    }

    /** The engine is gone, and so is what it watched and the calls it was in. */
    fun detach(engine: CallEngine) {
        engines -= engine
        shares.current?.takeIf { it.engine == engine }?.let(::dropScreenShare)
        for (call in book.releaseAll(engine)) {
            forget(call.key, if (call.phase == CallBook.Phase.RINGING) CallEnd.MISSED else CallEnd.LOCAL)
        }
    }

    val visible: Boolean get() = startedActivities > 0

    /** Whether this device is in a call, or getting into one. */
    val inCall: Boolean get() = book.all.any { it.capturing }

    // Dart's reports.

    /** Returns whether [call] rings anew, rather than again. */
    fun ring(call: CallBook.Call, labels: CallLabels?, avatarPath: String?, claim: RingClaim): Boolean {
        val rang = book[call.key]
        val anew = book.ring(call, claim)
        if (!anew && book[call.key] == rang) return false
        remember(call.key, labels, avatarPath)
        if (anew) startTelecom(call, CallAttributesCompat.DIRECTION_INCOMING)
        refresh()
        return anew
    }

    /** Whether Telecom took the call, and with it its audio. */
    fun dial(call: CallBook.Call, labels: CallLabels?, avatarPath: String?, engine: CallEngine, done: (Boolean) -> Unit) {
        remember(call.key, labels, avatarPath)
        telecom.remove(call.key)?.disconnect(CallEnd.LOCAL)
        book.dial(call, engine)
        val added = startTelecom(call, CallAttributesCompat.DIRECTION_OUTGOING)
        refresh()
        whenAdded(added, done)
    }

    fun answer(call: CallBook.Call, labels: CallLabels?, avatarPath: String?, engine: CallEngine, done: (Boolean) -> Unit) {
        remember(call.key, labels, avatarPath)
        if (pendingAnswer?.key == call.key) pendingAnswer = null
        val rang = book.answer(call, engine)
        val answered = book[call.key] ?: return done(false)
        val telecomCall = telecom[call.key].takeIf { rang }
            ?: startTelecom(answered, CallAttributesCompat.DIRECTION_INCOMING)
        telecomCall?.answer(answered.video)
        // Telecom told of the routes while the call rang, when no call screen
        // was there to hear of them, and tells again only once they change.
        routes[call.key]?.let { engine.send("routes", call.key.toMap() + it.toMap()) }
        refresh()
        whenAdded(telecomCall, done)
    }

    fun activate(key: CallKey) {
        if (!book.activate(key)) return
        telecom[key]?.setActive()
        refresh()
    }

    fun setVideo(key: CallKey, video: Boolean) {
        if (book.setVideo(key, video)) refresh()
    }

    /**
     * The user may have let the app record or film, which the service holds
     * only once it shows the calls anew.
     */
    fun permissionsChanged() {
        if (serviceTypesOutdated(service != null, wantedTypes(), heldTypes)) refresh()
    }

    fun route(key: CallKey, id: String) {
        telecom[key]?.route(id)
    }

    fun end(key: CallKey, end: CallEnd) {
        book.end(key) ?: return
        forget(key, end)
    }

    fun ringStopped(key: CallKey, eventId: String, end: CallEnd) {
        book.ringStopped(key, eventId) ?: return
        forget(key, end)
    }

    /** [claim] no longer watches the ring; nobody else may either. */
    fun release(key: CallKey, eventId: String, claim: RingClaim) {
        book.release(key, eventId, claim) ?: return
        forget(key, CallEnd.MISSED)
    }

    /**
     * [engine] is about to capture the screen for its share [id], the user
     * having agreed. Returns whether the service holds the screen for it,
     * without which Android lets nothing capture.
     */
    fun startScreenShare(engine: CallEngine, id: Long): Boolean {
        shares.current?.let(::dropScreenShare)
        val round = shares.start(engine, id)
        refresh()
        if (heldTypes and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION == 0) {
            dropScreenShare(round)
            return false
        }
        captureWatch = CaptureWatch(app) { screenShareOver(round) }.also { it.start() }
        return true
    }

    /** [engine] stopped capturing for its share [id], or never started. */
    fun stopScreenShare(engine: CallEngine, id: Long) {
        shares.of(engine, id)?.let(::dropScreenShare)
    }

    /**
     * The user stopped the share from the notification of the call [key];
     * [token] is of the share the notification was about.
     */
    fun stoppedSharingHere(key: CallKey, token: String?) {
        if (book.all.none { it.key == key && it.capturing }) return
        shares.of(token)?.let(::screenShareOver)
    }

    /**
     * The share ended outside the app's screens: the system stopped the
     * capture, or the user did, there or from the call's notification. The
     * engine stops sending what is left of it.
     */
    private fun screenShareOver(round: ShareRounds<CallEngine>.Round) {
        if (dropScreenShare(round)) round.engine.send("screenShareEnded", round.id)
    }

    private fun dropScreenShare(round: ShareRounds<CallEngine>.Round): Boolean {
        if (!shares.end(round)) return false
        captureWatch?.stop()
        captureWatch = null
        refresh()
        return true
    }

    fun pendingAnswer(): CallBook.Call? = pendingAnswer

    /** The call of [key] as the process knows it, if it does. */
    fun known(key: CallKey): CallBook.Call? = book[key]

    /**
     * The app gave up on answering the call of [key], which never rang for it
     * while the user waited, or which they left for another. Nothing shows
     * over the lock screen for it any more.
     */
    fun answerAbandoned(key: CallKey) {
        if (pendingAnswer?.key != key) return
        pendingAnswer = null
        if (book.all.isEmpty()) engines.forEach { it.callsOver() }
    }

    /** Hands the declines waiting for an engine to the one asking. */
    fun takeDeclines(): List<CallBook.Call> = pendingDeclines.toList().also { pendingDeclines.clear() }

    /**
     * Whether the engine taking declines is done; not if more came since it
     * last took them, for it to take those as well.
     */
    fun declinesTaken(): Boolean {
        if (pendingDeclines.isNotEmpty()) return false
        val done = declineEngine ?: return true
        declineEngine = null
        scope.launch { done.finish() }
        return true
    }

    // The user's actions on notifications and the system's.

    /**
     * The user answered the call of [key]. A notification that outlived the
     * process which rang it brings the call along as [shown], as nothing here
     * knows of it then.
     */
    fun answeredHere(key: CallKey, shown: CallBook.Call? = null) {
        val call = book[key] ?: shown?.takeIf { !it.rangOut() }
        if (call == null || call.phase != CallBook.Phase.RINGING) return
        if (book[key] == null) notifications.cancel(key.tag)
        pendingAnswer = call
        engines.forEach { it.send("answerPending", call.toMap()) }
    }

    /** As [answeredHere], for declining. */
    fun declinedHere(key: CallKey, shown: CallBook.Call? = null) {
        val call = book[key]
        if (call == null) {
            if (shown != null) declineWithoutEngine(shown)
            return
        }
        if (call.phase == CallBook.Phase.RINGING) {
            holderOf(key)?.send("decline", call.toMap())
            end(key, CallEnd.REJECTED)
        } else {
            hungUpHere(key)
        }
    }

    fun hungUpHere(key: CallKey) {
        holderOf(key)?.send("hangUp", key.toMap()) ?: end(key, CallEnd.LOCAL)
    }

    private fun declineWithoutEngine(call: CallBook.Call) {
        notifications.cancel(call.key.tag)
        if (call.rangOut()) return
        pendingDeclines += call
        if (declineEngine == null) declineEngine = DeclineEngine.start(app)
    }

    override fun answered(key: CallKey) {
        answeredHere(key)
        if (!visible) {
            val call = book[key] ?: return
            val launch = CallNotifications.showing(app, call, CallNotifications.ACTION_ANSWER)
            try {
                app.startActivity(launch)
            } catch (_: Exception) {
                // The notification stays up for the user to open the app with.
            }
        }
    }

    override fun disconnected(key: CallKey) {
        telecom.remove(key)
        declinedHere(key)
    }

    override fun muted(key: CallKey, muted: Boolean) {
        holderOf(key)?.send("mute", key.toMap() + ("muted" to muted))
    }

    override fun routes(key: CallKey, available: List<CallEndpointCompat>, current: CallEndpointCompat?) {
        val told = Routes(available, current)
        routes[key] = told
        holderOf(key)?.send("routes", key.toMap() + told.toMap())
        holdProximity()
    }

    // The service.

    fun serviceStarted(started: CallService) {
        service = started
        serviceRequested = false
        if (book.all.isEmpty()) {
            // Android wants a service it was asked to start in the foreground
            // to go there, even when the call ended meanwhile.
            lastPrimary?.let { show(started, it) }
        }
        refresh()
    }

    fun serviceStopped(stopped: CallService) {
        if (service == stopped) {
            service = null
            heldTypes = 0
            shownInService = null
        }
    }

    private fun refresh() {
        val calls = book.all
        val primary = calls.firstOrNull { it.capturing } ?: calls.lastOrNull()
        val running = service
        when {
            primary == null -> running?.let(::stop)
            running != null -> show(running, primary)
            !serviceRequested -> requestService()
        }
        holdProximity()
        lastPrimary = primary ?: lastPrimary
        val awaitingService = if (serviceRequested) primary?.key else null
        for (call in calls) {
            val shownElsewhere = call.key == shownInService?.key || call.key == awaitingService
            if (call.phase == CallBook.Phase.RINGING && !shownElsewhere) {
                notifications.post(call.key.tag, notifications.build(call, labelsOf(call), avatars[call.key], inService = false))
            } else {
                notifications.cancel(call.key.tag)
            }
        }
    }

    private fun requestService() {
        serviceRequested = try {
            ContextCompat.startForegroundService(app, Intent(app, CallService::class.java))
            true
        } catch (_: Exception) {
            // Android won't start it from the background; the ring's own
            // notification stands in until the app is in sight.
            false
        }
    }

    private fun wantedTypes(): Int = serviceTypesOf(
        book.all,
        visible,
        heldTypes,
        mayUse(Manifest.permission.RECORD_AUDIO),
        mayUse(Manifest.permission.CAMERA),
        sharing = shares.current != null,
    )

    private fun show(running: CallService, primary: CallBook.Call) {
        val wanted = wantedTypes()
        val types = serviceTypesToTry(wanted).firstOrNull { tried ->
            val sharing = tried and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION != 0
            val shared = shares.current?.token.takeIf { sharing }
            val notification = notifications.build(primary, labelsOf(primary), avatars[primary.key], inService = true, shared)
            startForeground(running, notification, tried)
        }
        if (types == null) {
            stop(running)
            return
        }
        heldTypes = types
        shownInService = primary
    }

    private fun startForeground(running: CallService, notification: Notification, types: Int): Boolean = try {
        ServiceCompat.startForeground(running, CallNotifications.SERVICE_NOTIFICATION_ID, notification, types)
        true
    } catch (_: Exception) {
        // Android refuses the types this moment allows none of.
        false
    }

    private fun stop(running: CallService) {
        ServiceCompat.stopForeground(running, ServiceCompat.STOP_FOREGROUND_REMOVE)
        running.stopSelf()
        service = null
        heldTypes = 0
        shownInService = null
    }

    private fun mayUse(permission: String) =
        ContextCompat.checkSelfPermission(app, permission) == PackageManager.PERMISSION_GRANTED

    // Bookkeeping.

    private fun remember(key: CallKey, callLabels: CallLabels?, avatarPath: String?) {
        callLabels?.let {
            labels[key] = it
            lastLabels = it
        }
        avatarPath?.let { avatars[key] = it }
    }

    private fun forget(key: CallKey, end: CallEnd) {
        telecom.remove(key)?.disconnect(end)
        routes.remove(key)
        if (pendingAnswer?.key == key) pendingAnswer = null
        notifications.cancel(key.tag)
        if (!inCall) shares.current?.let(::screenShareOver)
        refresh()
        labels.remove(key)
        avatars.remove(key)
        if (book.all.isEmpty()) engines.forEach { it.callsOver() }
    }

    private fun holderOf(key: CallKey): CallEngine? = book.holderOf(key)

    private fun holdProximity() {
        proximity?.hold(atTheEar(book.all, routes.filterValues { it.atEarpiece }.keys, sharing = shares.current != null))
    }

    private fun labelsOf(call: CallBook.Call): CallLabels =
        labels[call.key] ?: lastLabels ?: CallLabels("", "", "", "", "", "", "", "", "", "", "")

    private fun startTelecom(call: CallBook.Call, direction: Int): TelecomCall? {
        val manager = telecomManager ?: return null
        val attributes = CallAttributesCompat(
            displayName = call.name,
            address = Uri.fromParts("matrix", call.roomId, null),
            direction = direction,
            callType = if (call.video) CallAttributesCompat.CALL_TYPE_VIDEO_CALL else CallAttributesCompat.CALL_TYPE_AUDIO_CALL,
            callCapabilities = 0,
        )
        val telecomCall = TelecomCall(call.key, attributes, this)
        telecom[call.key] = telecomCall
        telecomCall.start(scope, manager)
        return telecomCall
    }

    private fun whenAdded(call: TelecomCall?, done: (Boolean) -> Unit) {
        if (call == null) return done(false)
        scope.launch { done(call.added.await()) }
    }

    private object Visibility : Application.ActivityLifecycleCallbacks {
        override fun onActivityStarted(activity: Activity) {
            startedActivities++
            if (startedActivities == 1) refresh()
        }

        override fun onActivityStopped(activity: Activity) {
            startedActivities--
        }

        override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
        /** The user may have let the app record or film in a dialog over it. */
        override fun onActivityResumed(activity: Activity) = permissionsChanged()
        override fun onActivityPaused(activity: Activity) {}
        override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
        override fun onActivityDestroyed(activity: Activity) {}
    }
}

fun CallBook.Call.toMap(): Map<String, Any?> = mapOf(
    "roomId" to roomId,
    "accountId" to accountId,
    "eventId" to eventId,
    "callerId" to callerId,
    "name" to name,
    "video" to video,
    "expiresAtMillis" to expiresAtMillis,
)

/** Whether Rust stopped counting the ring, which a notification may outlive. */
fun CallBook.Call.rangOut(now: Long = System.currentTimeMillis()): Boolean =
    expiresAtMillis != null && expiresAtMillis <= now

fun CallKey.toMap(): Map<String, Any?> = mapOf("accountId" to accountId, "roomId" to roomId)

fun keyOf(map: Map<*, *>): CallKey? {
    val roomId = map["roomId"] as? String ?: return null
    return CallKey(map["accountId"] as? String, roomId)
}

/** A screen share of [engine], which numbers its shares with [id]. */

/** Where a call may play, and where it does. */
class Routes(private val available: List<CallEndpointCompat>, private val current: CallEndpointCompat?) {
    val atEarpiece: Boolean get() = current?.type == CallEndpointCompat.TYPE_EARPIECE

    fun toMap(): Map<String, Any?> = mapOf(
        "routes" to available.map { it.toMap() },
        "current" to current?.identifier?.toString(),
    )
}

fun CallEndpointCompat.toMap(): Map<String, Any?> = mapOf(
    "id" to identifier.toString(),
    "name" to name.toString(),
    "kind" to when (type) {
        CallEndpointCompat.TYPE_EARPIECE -> "earpiece"
        CallEndpointCompat.TYPE_SPEAKER -> "speaker"
        CallEndpointCompat.TYPE_BLUETOOTH -> "bluetooth"
        CallEndpointCompat.TYPE_WIRED_HEADSET -> "wiredHeadset"
        CallEndpointCompat.TYPE_STREAMING -> "streaming"
        else -> "unknown"
    },
)

fun callOf(map: Map<*, *>): CallBook.Call? {
    val roomId = map["roomId"] as? String ?: return null
    return CallBook.Call(
        roomId = roomId,
        accountId = map["accountId"] as? String,
        eventId = map["eventId"] as? String,
        callerId = map["callerId"] as? String,
        name = map["name"] as? String ?: roomId,
        direction = CallBook.Direction.INCOMING,
        phase = CallBook.Phase.RINGING,
        video = map["video"] as? Boolean ?: false,
        expiresAtMillis = (map["expiresAtMillis"] as? Number)?.toLong(),
    )
}
