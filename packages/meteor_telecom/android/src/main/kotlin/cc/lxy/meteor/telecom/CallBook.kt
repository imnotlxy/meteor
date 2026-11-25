package cc.lxy.meteor.telecom

/**
 * The calls of the process as Telecom, the foreground service and the call
 * notification see them, one per account and room, with no Android in it.
 *
 * Every engine [E] of the process reports to the same book. A ringing call
 * rings for as long as someone holds a [Claim] on it: each engine that rang
 * it holds one until its watch of the ring ends, and a ring nobody watches
 * any more ends with the last claim let go. A call this device dialed or
 * answered belongs to the engine that did, and ends with it.
 */
class CallBook<E> {
    enum class Direction { INCOMING, OUTGOING }

    enum class Phase {
        /** Ringing here, unanswered. */
        RINGING,

        /** This device rings the others, who did not answer yet. */
        DIALING,

        /** The user answered here, and the app is getting into the call. */
        ANSWERING,
        ACTIVE,
    }

    /** Two accounts of the device may ring in, or call from, the same room. */
    data class Key(val accountId: String?, val roomId: String) {
        /** One string per call, as for the tag of its notification. */
        val tag: String get() = "${accountId.orEmpty()}\n$roomId"
    }

    data class Call(
        val roomId: String,
        val accountId: String?,
        /** The notification that rang, for an incoming call. */
        val eventId: String?,
        val callerId: String?,
        val name: String,
        val direction: Direction,
        val phase: Phase,
        val video: Boolean,
        /** When Rust stops counting the ring, in milliseconds since the epoch. */
        val expiresAtMillis: Long?,
    ) {
        val key: Key get() = Key(accountId, roomId)

        /** Whether the call has the microphone, as against only ringing. */
        val capturing: Boolean get() = phase != Phase.RINGING
    }

    /** One watch of a ring, by the engine that rang it. */
    data class Claim<E>(val engine: E, val id: Long)

    private class Entry<E>(var call: Call, val claims: LinkedHashSet<Claim<E>>, var owner: E?)

    private val entries = LinkedHashMap<Key, Entry<E>>()

    val all: List<Call> get() = entries.values.map { it.call }

    operator fun get(key: Key): Call? = entries[key]?.call

    /**
     * Whether [call] is new, rather than a ring of a call the book has. The
     * claim holds it either way while the call still rings for that event.
     *
     * A ring that outlasts the one the book has is of a later notification,
     * as the caller who hung up and calls again sends: the call rings on for
     * it, and what happens to the earlier ring no longer ends it.
     */
    fun ring(call: Call, claim: Claim<E>): Boolean {
        val known = entries[call.key]
        val ringing = call.copy(direction = Direction.INCOMING, phase = Phase.RINGING)
        if (known == null) {
            entries[call.key] = Entry(ringing, linkedSetOf(claim), owner = null)
            return true
        }
        if (known.call.phase != Phase.RINGING) return false
        if (known.call.eventId == call.eventId) {
            known.claims += claim
        } else if (ringing.outlasts(known.call)) {
            known.call = ringing
            known.claims.clear()
            known.claims += claim
        }
        return false
    }

    fun dial(call: Call, engine: E) {
        val dialing = call.copy(direction = Direction.OUTGOING, phase = Phase.DIALING)
        entries[call.key] = Entry(dialing, LinkedHashSet(), owner = engine)
    }

    /**
     * The user answered [call] here, in [engine]. Returns whether it rang here
     * before, so that Telecom answers the call it has rather than being told
     * of a new one. The answer, not the ring, tells whether the call has
     * video: a call that rang with it may be answered without.
     */
    fun answer(call: Call, engine: E): Boolean {
        val known = entries[call.key]?.call
        val rang = known != null && known.phase == Phase.RINGING
        val answering = (known ?: call.copy(direction = Direction.INCOMING)).copy(phase = Phase.ANSWERING, video = call.video)
        entries[call.key] = Entry(answering, LinkedHashSet(), owner = engine)
        return rang
    }

    /** Returns whether the call went active with this. */
    fun activate(key: Key): Boolean {
        val entry = entries[key] ?: return false
        if (entry.call.phase == Phase.ACTIVE || entry.call.phase == Phase.RINGING) return false
        entry.call = entry.call.copy(phase = Phase.ACTIVE)
        return true
    }

    fun setVideo(key: Key, video: Boolean): Boolean {
        val entry = entries[key] ?: return false
        if (entry.call.video == video) return false
        entry.call = entry.call.copy(video = video)
        return true
    }

    /** The call this device was in or rang for, which is over. */
    fun end(key: Key): Call? = entries.remove(key)?.call

    /**
     * The ring of [eventId] stopped. Only a call still ringing ends with it:
     * once answered here, the ring stops because of that.
     */
    fun ringStopped(key: Key, eventId: String): Call? {
        val entry = entries[key] ?: return null
        if (!entry.rings(eventId)) return null
        return entries.remove(key)?.call
    }

    /**
     * [claim] no longer watches the ring of [eventId]. Returns the call if
     * that was the last claim on it, which ends it.
     */
    fun release(key: Key, eventId: String, claim: Claim<E>): Call? {
        val entry = entries[key] ?: return null
        if (!entry.rings(eventId) || !entry.claims.remove(claim) || entry.claims.isNotEmpty()) return null
        return entries.remove(key)?.call
    }

    /**
     * [engine] is gone, and with it its watches of rings and the calls it
     * dialed or answered. Returns the calls that ended with it.
     */
    fun releaseAll(engine: E): List<Call> {
        val ended = entries.filterValues { entry ->
            if (entry.call.phase == Phase.RINGING) {
                entry.claims.removeAll { it.engine == engine }
                entry.claims.isEmpty()
            } else {
                entry.owner == engine
            }
        }
        ended.keys.forEach(entries::remove)
        return ended.values.map { it.call }
    }

    /**
     * The engine that hears of what the user does to the call: the first to
     * ring it of those still watching, or the one that dialed or answered it.
     */
    fun holderOf(key: Key): E? {
        val entry = entries[key] ?: return null
        return entry.owner ?: entry.claims.firstOrNull()?.engine
    }

    private fun Call.outlasts(other: Call): Boolean {
        val until = expiresAtMillis ?: return false
        return other.expiresAtMillis?.let { until > it } ?: false
    }

    private fun Entry<E>.rings(eventId: String) = call.phase == Phase.RINGING && call.eventId == eventId
}
