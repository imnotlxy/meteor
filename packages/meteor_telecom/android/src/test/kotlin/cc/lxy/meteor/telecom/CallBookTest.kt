package cc.lxy.meteor.telecom

import android.content.pm.ServiceInfo
import android.os.Build
import android.telecom.DisconnectCause
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CallBookTest {
    private fun call(
        roomId: String = "!room",
        eventId: String? = "\$ring",
        video: Boolean = false,
        accountId: String? = "me",
    ) = CallBook.Call(
        roomId = roomId,
        accountId = accountId,
        eventId = eventId,
        callerId = "@alice",
        name = "Alice",
        direction = CallBook.Direction.INCOMING,
        phase = CallBook.Phase.RINGING,
        video = video,
        expiresAtMillis = 90_000,
    )

    private val room = CallBook.Key("me", "!room")
    private fun claim(engine: String, id: Long = 1) = CallBook.Claim(engine, id)

    @Test
    fun aRingThatTwoEnginesReportIsOneCall() {
        val book = CallBook<String>()
        assertTrue(book.ring(call(), claim("app")))
        assertFalse(book.ring(call(), claim("push")))
        assertEquals(1, book.all.size)
    }

    @Test
    fun theEngineThatRangFirstHearsOfTheUsersActionsWhileItWatches() {
        val book = CallBook<String>()
        book.ring(call(), claim("app"))
        book.ring(call(), claim("push"))
        assertEquals("app", book.holderOf(room))
        assertNull(book.release(room, "\$ring", claim("app")))
        assertEquals("push", book.holderOf(room))
    }

    @Test
    fun aRingEndsWithTheLastClaimLetGo() {
        val book = CallBook<String>()
        book.ring(call(), claim("app", 1))
        book.ring(call(), claim("app", 2))
        book.ring(call(), claim("push"))
        assertNull(book.release(room, "\$ring", claim("app", 1)))
        assertNull(book.release(room, "\$ring", claim("app", 1)))
        assertNull(book.release(room, "\$ring", claim("push")))
        assertEquals(CallBook.Phase.RINGING, book.release(room, "\$ring", claim("app", 2))?.phase)
        assertNull(book[room])
    }

    @Test
    fun aClaimOnAnEarlierRingHoldsNothing() {
        val book = CallBook<String>()
        book.ring(call(), claim("app"))
        book.ring(call(eventId = "\$older"), claim("push"))
        assertNull(book.release(room, "\$older", claim("push")))
        assertEquals(CallBook.Phase.RINGING, book.release(room, "\$ring", claim("app"))?.phase)
    }

    @Test
    fun aGoneEngineEndsTheRingsOnlyItWatchedAndTheCallsItWasIn() {
        val book = CallBook<String>()
        book.ring(call(), claim("app"))
        book.ring(call(roomId = "!both"), claim("app"))
        book.ring(call(roomId = "!both"), claim("push"))
        book.dial(call(roomId = "!out"), "app")
        book.answer(call(roomId = "!in"), "push")
        val ended = book.releaseAll("app").map { it.roomId }
        assertEquals(listOf("!room", "!out"), ended)
        assertEquals(listOf("!both", "!in"), book.all.map { it.roomId })
        assertEquals("push", book.holderOf(CallBook.Key("me", "!both")))
    }

    @Test
    fun theCallsOfTwoAccountsInOneRoomAreTwo() {
        val book = CallBook<String>()
        val other = CallBook.Key("other", "!room")
        assertTrue(book.ring(call(), claim("app")))
        assertTrue(book.ring(call(accountId = "other"), claim("app", 2)))
        assertNotNull(book.ringStopped(other, "\$ring"))
        assertEquals(CallBook.Phase.RINGING, book[room]?.phase)
        assertNotEquals(room.tag, other.tag)
    }

    @Test
    fun theEndOfARingEndsTheCallOnlyWhileItRings() {
        val book = CallBook<String>()
        book.ring(call(), claim("app"))
        assertTrue(book.answer(call(), "app"))
        assertNull(book.ringStopped(room, "\$ring"))
        assertNull(book.release(room, "\$ring", claim("app")))
        assertEquals(CallBook.Phase.ANSWERING, book[room]?.phase)

        val other = CallBook.Key("me", "!other")
        book.ring(call(roomId = "!other"), claim("app"))
        assertNull(book.ringStopped(other, "\$older"))
        assertEquals(CallBook.Phase.RINGING, book.ringStopped(other, "\$ring")?.phase)
        assertNull(book[other])
    }

    @Test
    fun answeringACallThatNeverRangHereStartsIt() {
        val book = CallBook<String>()
        assertFalse(book.answer(call(), "app"))
        assertEquals(CallBook.Phase.ANSWERING, book[room]?.phase)
        assertEquals("app", book.holderOf(room))
        assertTrue(book.activate(room))
        assertFalse(book.activate(room))
    }

    @Test
    fun aRingingCallIsNotActiveBeforeItIsAnswered() {
        val book = CallBook<String>()
        book.ring(call(), claim("app"))
        assertFalse(book.activate(room))
        val out = CallBook.Key("me", "!out")
        book.dial(call(roomId = "!out"), "app")
        assertEquals(CallBook.Direction.OUTGOING, book[out]?.direction)
        assertTrue(book.activate(out))
    }

    @Test
    fun aNotificationCarriesTheWholeCall() {
        val ringing = call(video = true)
        assertEquals(ringing, callOf(ringing.toMap()))
        assertEquals(call(accountId = null), callOf(call(accountId = null).toMap()))
    }

    @Test
    fun aRingRustStoppedCountingIsOver() {
        assertFalse(call().rangOut(now = 89_999))
        assertTrue(call().rangOut(now = 90_000))
        assertFalse(call().copy(expiresAtMillis = null).rangOut(now = Long.MAX_VALUE))
    }

    @Test
    fun everyEndGoesByACauseTelecomTakes() {
        val taken = setOf(
            DisconnectCause.LOCAL,
            DisconnectCause.REMOTE,
            DisconnectCause.MISSED,
            DisconnectCause.REJECTED,
        )
        for (end in CallEnd.entries) assertTrue(end.name, end.disconnectCode in taken)
        assertEquals(DisconnectCause.MISSED, CallEnd.named("MISSED").disconnectCode)
        assertEquals(DisconnectCause.REJECTED, CallEnd.named("REJECTED").disconnectCode)
        assertNotEquals(DisconnectCause.MISSED, CallEnd.named("ANSWERED_ELSEWHERE").disconnectCode)
        assertEquals(CallEnd.OTHER, CallEnd.named("something newer"))
    }

    @Test
    fun theScreenGoesOffAtTheEarOnlyInACallAtTheEarpiece() {
        val answered = call().copy(phase = CallBook.Phase.ANSWERING)
        assertTrue(atTheEar(listOf(answered), setOf(room)))
        assertFalse(atTheEar(listOf(answered), emptySet()))
        assertFalse(atTheEar(listOf(call()), setOf(room)))
        assertFalse(atTheEar(emptyList(), setOf(room)))
    }

    private val phone = ServiceInfo.FOREGROUND_SERVICE_TYPE_PHONE_CALL
    private val microphone = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
    private val camera = ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA

    private fun types(vararg calls: CallBook.Call, visible: Boolean = true, held: Int = 0, mayFilm: Boolean = true) =
        serviceTypesOf(calls.toList(), visible, held, mayRecord = true, mayFilm = mayFilm)

    @Test
    fun noCallNeedsNoService() {
        assertEquals(0, types())
    }

    @Test
    fun aRingIsAPhoneCallWithoutTheMicrophone() {
        assertEquals(phone, types(call()))
        assertEquals(phone, types(call(video = true)))
    }

    @Test
    fun aCallCapturesTheMicrophoneAndTheCameraForVideo() {
        val answered = call().copy(phase = CallBook.Phase.ACTIVE)
        assertEquals(phone or microphone, types(answered))
        assertEquals(phone or microphone or camera, types(answered.copy(video = true)))
        assertEquals(phone or microphone, types(answered.copy(video = true), mayFilm = false))
    }

    @Test
    fun outOfSightTheServiceKeepsOnlyWhatItHolds() {
        val answered = call(video = true).copy(phase = CallBook.Phase.ACTIVE)
        assertEquals(phone, types(answered, visible = false))
        assertEquals(phone or microphone, types(answered, visible = false, held = phone or microphone))
        assertEquals(
            phone or microphone or camera,
            types(answered, visible = false, held = phone or microphone or camera),
        )
    }

    @Test
    fun withoutTheRightToTheFullScreenARingIsAHeadsUp() {
        val upsideDownCake = Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        assertEquals(RingAlert.FULL_SCREEN, ringAlertOf(upsideDownCake - 1) { false })
        assertEquals(RingAlert.FULL_SCREEN, ringAlertOf(upsideDownCake) { true })
        assertEquals(RingAlert.HEADS_UP, ringAlertOf(upsideDownCake) { false })
    }
}
