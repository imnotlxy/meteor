package cc.lxy.meteor.telecom

import android.content.pm.ServiceInfo
import android.os.Build
import android.telecom.DisconnectCause

/**
 * Why a call ends, as Dart names it. Telecom tells the user and other
 * devices of the car or watch by its [DisconnectCause].
 */
enum class CallEnd(val disconnectCode: Int) {
    /** The user hung up here. */
    LOCAL(DisconnectCause.LOCAL),

    /** The others left or declined, or the room closed for calls. */
    REMOTE(DisconnectCause.REMOTE),

    /** The ring this device sent ran out with nobody answering. */
    CANCELED(DisconnectCause.CANCELED),

    /** The ring here stopped before the user picked it up. */
    MISSED(DisconnectCause.MISSED),

    /** The user declined the ring, here or on another device. */
    REJECTED(DisconnectCause.REJECTED),

    ANSWERED_ELSEWHERE(DisconnectCause.ANSWERED_ELSEWHERE),
    ERROR(DisconnectCause.ERROR),

    /** Another device or a moderator took this device out of the call. */
    OTHER(DisconnectCause.OTHER);

    companion object {
        fun named(name: String?): CallEnd = entries.firstOrNull { it.name == name } ?: OTHER
    }
}

/**
 * The foreground service types the calls need. Android 14 lets an app
 * start capturing in a foreground service only while it is visible, so the
 * microphone and the camera join when the app is [visible] or the service
 * already holds them ([held]), and only once the user let the app use them
 * ([mayRecord], [mayFilm]). `0` stops the service.
 */
fun serviceTypesOf(
    calls: Collection<CallBook.Call>,
    visible: Boolean,
    held: Int,
    mayRecord: Boolean,
    mayFilm: Boolean,
): Int {
    if (calls.isEmpty()) return 0
    var types = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
    val capturing = calls.filter { it.capturing }
    fun mayAdd(type: Int) = visible || (held and type) != 0
    val microphone = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
    if (capturing.isNotEmpty() && mayRecord && mayAdd(microphone)) types = types or microphone
    val camera = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
    if (capturing.any { it.video } && mayFilm && mayAdd(camera)) types = types or camera
    return types
}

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
