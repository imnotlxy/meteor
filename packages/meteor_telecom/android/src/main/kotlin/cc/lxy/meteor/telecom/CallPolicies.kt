package cc.lxy.meteor.telecom

import android.content.pm.ServiceInfo
import android.os.Build
import android.telecom.DisconnectCause
import android.view.Display

/**
 * Why a call ends, as Dart names it. Telecom takes only four causes from an
 * app that keeps its own calls and throws at any other, which would leave it
 * with a call nothing ends any more, so every end goes by one of the four.
 */
enum class CallEnd(val disconnectCode: Int) {
    /** The user hung up here. */
    LOCAL(DisconnectCause.LOCAL),

    /** The others left or declined, or the room closed for calls. */
    REMOTE(DisconnectCause.REMOTE),

    /** The ring this device sent ran out with nobody answering. */
    CANCELED(DisconnectCause.LOCAL),

    /** The ring here stopped before the user picked it up. */
    MISSED(DisconnectCause.MISSED),

    /** The user declined the ring, here or on another device. */
    REJECTED(DisconnectCause.REJECTED),

    /** Not missed: the user has the call, on another device. */
    ANSWERED_ELSEWHERE(DisconnectCause.REJECTED),
    ERROR(DisconnectCause.LOCAL),

    /** Another device or a moderator took this device out of the call. */
    OTHER(DisconnectCause.REMOTE);

    companion object {
        fun named(name: String?): CallEnd = entries.firstOrNull { it.name == name } ?: OTHER
    }
}

/**
 * The foreground service types the calls need. Android 14 lets an app
 * start capturing in a foreground service only while it is visible, so the
 * microphone and the camera join when the app is [visible] or the service
 * already holds them ([held]), and only once the user let the app use them
 * ([mayRecord], [mayFilm]). The screen joins while the call shares it
 * ([sharing]), which Android allows from the moment the user agreed to it.
 * `0` stops the service.
 */
fun serviceTypesOf(
    calls: Collection<CallBook.Call>,
    visible: Boolean,
    held: Int,
    mayRecord: Boolean,
    mayFilm: Boolean,
    sharing: Boolean = false,
): Int {
    if (calls.isEmpty()) return 0
    var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
    val capturing = calls.filter { it.capturing }
    fun mayAdd(type: Int) = visible || (held and type) != 0
    val microphone = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
    if (capturing.isNotEmpty() && mayRecord && mayAdd(microphone)) types = types or microphone
    val camera = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
    if (capturing.any { it.video } && mayFilm && mayAdd(camera)) types = types or camera
    if (capturing.isNotEmpty() && sharing) types = types or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
    return types
}

/**
 * Whether the running service must show the call anew to hold the types it
 * now needs ([wanted]) in place of those it holds ([held]): Android adds a
 * type only when the service starts in the foreground again, and the user
 * may have let the app record or film since it last did.
 */
fun serviceTypesOutdated(running: Boolean, wanted: Int, held: Int): Boolean = running && wanted != held

/**
 * What the service asks for in turn until Android grants one. It refuses the
 * screen once the capture the user agreed to is over, which must not cost the
 * call its microphone.
 */
fun serviceTypesToTry(wanted: Int): List<Int> = listOf(
    wanted,
    wanted and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION.inv(),
    ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL,
).distinct()

/**
 * The virtual display the capture of a shared screen is drawn to, known by
 * the name WebRTC gives it (flutter_webrtc's `OrientationAwareScreenCapturer`,
 * which makes one for a capture and resizes it from then on): other displays
 * come and go while the screen is shared, a monitor plugged in, or another
 * app's virtual display.
 * When the user or the system stops the capture, Android switches the display
 * off and leaves it there, and tells only WebRTC, which keeps it to itself.
 * The display is also off while the screen is, and nothing tells the two
 * apart, so a share ends with either.
 */
class CapturedDisplay {
    private var captured: Int? = null

    fun added(display: Int, name: String?) {
        if (captured == null && name == NAME) captured = display
    }

    /** [state] is that of [display] after it changed, `null` once it is gone. */
    fun over(display: Int, state: Int?): Boolean =
        display == captured && (state == null || state == Display.STATE_OFF)

    companion object {
        const val NAME = "WebRTC_ScreenCapture"
    }
}

/**
 * The screen shares of the process, one at a time, each a round of its own:
 * engines number their shares alike, and the stop button of a notification
 * may be pressed, or its broadcast arrive, when the next share runs already.
 * [process] sets the rounds apart from those of a process before this one.
 */
class ShareRounds<E>(private val process: String) {
    inner class Round(val engine: E, val id: Long, number: Long) {
        /** Names this round to whatever stops it from outside the app. */
        val token = "$process/$number/$id"
    }

    private var rounds = 0L

    var current: Round? = null
        private set

    /** The share [id] of [engine] takes the place of the one before it. */
    fun start(engine: E, id: Long): Round = Round(engine, id, ++rounds).also { current = it }

    /** Ends [round] if it still runs, and returns whether it did. */
    fun end(round: Round): Boolean {
        if (current !== round) return false
        current = null
        return true
    }

    fun of(engine: E, id: Long): Round? = current?.takeIf { it.engine == engine && it.id == id }

    fun of(token: String?): Round? = current?.takeIf { it.token == token }
}

/**
 * The question whether the screen may be captured, which flutter_webrtc puts
 * through a fragment of the activity and answers only if that came to ask:
 * without an activity, or with one that saved its state, it drops the
 * question and says nothing (`GetUserMediaImpl.screenRequestPermissions`).
 * The answer reaches the activity before it resumes, so a question still
 * open when the activity resumes, or is gone, has no answer coming.
 */
class ScreenConsent {
    private var asking: Long? = null

    /**
     * Whether the question of share [id] can be put now, to an activity the
     * user is in ([resumed]): one behind something else would only ask once
     * it resumes, which is when the question counts as over.
     */
    fun begin(id: Long, resumed: Boolean): Boolean {
        asking = if (resumed) id else null
        return resumed
    }

    /** The share whose question is over, as its activity resumed or left. */
    fun over(): Long? = asking.also { asking = null }
}

/**
 * Whether the user may hold the phone to the ear: in one of [calls], with
 * its sound at the earpiece ([atEarpiece]). A ring plays aloud whatever
 * route Telecom has ready for it. Not while [sharing] the screen, which ends
 * once the screen is off.
 */
fun atTheEar(calls: Collection<CallBook.Call>, atEarpiece: Set<CallBook.Key>, sharing: Boolean = false): Boolean =
    !sharing && calls.any { it.capturing && it.key in atEarpiece }

enum class RingAlert {
    /** Over whatever is on screen, and over the lock screen. */
    FULL_SCREEN,

    /** A heads-up notification, when the user took the full screen away. */
    HEADS_UP,
}

/**
 * Android 14 grants full screen intents only to calling and alarm apps the
 * user, or the store, let use them; before that every app may.
 */
fun ringAlertOf(sdk: Int, canUseFullScreenIntent: () -> Boolean): RingAlert =
    if (sdk < Build.VERSION_CODES.UPSIDE_DOWN_CAKE || canUseFullScreenIntent()) {
        RingAlert.FULL_SCREEN
    } else {
        RingAlert.HEADS_UP
    }
