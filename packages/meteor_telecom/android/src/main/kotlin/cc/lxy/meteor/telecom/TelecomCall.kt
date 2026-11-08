package cc.lxy.meteor.telecom

import android.telecom.DisconnectCause
import androidx.core.telecom.CallAttributesCompat
import androidx.core.telecom.CallControlScope
import androidx.core.telecom.CallEndpointCompat
import androidx.core.telecom.CallsManager
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.launch

/** What Telecom asks of, or tells about, a call. */
interface TelecomEvents {
    /** The system answered the ringing call, such as from a headset. */
    fun answered(key: CallKey)

    /** The system ended the call, such as from a car. */
    fun disconnected(key: CallKey)

    fun muted(key: CallKey, muted: Boolean)

    fun routes(key: CallKey, available: List<CallEndpointCompat>, current: CallEndpointCompat?)
}

/**
 * One call as Telecom has it: `addCall` keeps it for as long as its scope
 * runs, which the commands sent here act in until one disconnects it.
 */
class TelecomCall(
    private val key: CallKey,
    private val attributes: CallAttributesCompat,
    private val events: TelecomEvents,
) {
    private val commands = Channel<suspend CallControlScope.() -> Unit>(Channel.UNLIMITED)

    /** Whether Telecom took the call, and with it its audio. */
    val added = CompletableDeferred<Boolean>()
    private var ending = false

    fun start(scope: CoroutineScope, manager: CallsManager) {
        scope.launch {
            try {
                manager.addCall(
                    attributes,
                    onAnswer = { events.answered(key) },
                    onDisconnect = { if (!ending) events.disconnected(key) },
                    onSetActive = {},
                    onSetInactive = {},
                ) {
                    added.complete(true)
                    launch {
                        combine(availableEndpoints, currentCallEndpoint) { available, current ->
                            available to current
                        }.collect { (available, current) -> events.routes(key, available, current) }
                    }
                    launch { isMuted.drop(1).collect { events.muted(key, it) } }
                    launch { for (command in commands) command() }
                }
            } catch (_: Exception) {
                // Telecom refused or dropped the call; the app goes on without it.
            } finally {
                added.complete(false)
            }
        }
    }

    fun answer(video: Boolean) = commands.trySend {
        answer(if (video) CallAttributesCompat.CALL_TYPE_VIDEO_CALL else CallAttributesCompat.CALL_TYPE_AUDIO_CALL)
    }

    fun setActive() = commands.trySend { setActive() }

    fun route(id: String) = commands.trySend {
        availableEndpoints.first().firstOrNull { it.identifier.toString() == id }?.let {
            requestEndpointChange(it)
        }
    }

    fun disconnect(end: CallEnd) {
        ending = true
        commands.trySend {
            disconnect(DisconnectCause(end.disconnectCode))
            cancel()
        }
        commands.close()
    }
}
