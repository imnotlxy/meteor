package cc.lxy.meteor.telecom

import android.content.pm.ServiceInfo
import android.os.Build
import android.telecom.DisconnectCause
import android.view.Display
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
        expiresAtMillis: Long? = 90_000,
    ) = CallBook.Call(
        roomId = roomId,
        accountId = accountId,
        eventId = eventId,
        callerId = "@alice",
        name = "Alice",
        direction = CallBook.Direction.INCOMING,
        phase = CallBook.Phase.RINGING,
        video = video,
        expiresAtMillis = expiresAtMillis,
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
    fun aLaterRingOfTheRoomRingsOnPastTheEndOfTheEarlierOne() {
        val book = CallBook<String>()
        book.ring(call(eventId = "\$older", expiresAtMillis = 30_000), claim("app", 1))
        assertFalse(book.ring(call(expiresAtMillis = 40_000), claim("app", 2)))
        assertEquals("\$ring", book[room]?.eventId)
        assertNull(book.ringStopped(room, "\$older"))
        assertNull(book.release(room, "\$older", claim("app", 1)))
        assertEquals(CallBook.Phase.RINGING, book[room]?.phase)
        assertEquals("\$ring", book.release(room, "\$ring", claim("app", 2))?.eventId)
    }

    @Test
    fun aRingDoesNotTakeOverACallAnsweredHere() {
        val book = CallBook<String>()
        book.ring(call(eventId = "\$older", expiresAtMillis = 30_000), claim("app", 1))
        book.answer(call(eventId = "\$older"), "app")
        assertFalse(book.ring(call(expiresAtMillis = 40_000), claim("app", 2)))
        assertEquals(CallBook.Phase.ANSWERING, book[room]?.phase)
        assertEquals("\$older", book[room]?.eventId)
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
    fun aCallThatRangWithVideoGoesOnAsItWasAnswered() {
        val book = CallBook<String>()
        book.ring(call(video = true), claim("app"))
        assertTrue(book.answer(call(video = false), "app"))
        assertEquals(false, book[room]?.video)
        assertTrue(book.setVideo(room, true))
        assertEquals(true, book[room]?.video)
    }

    @Test
    fun theNotificationOfACallInProgressFollowsItsVideo() {
        val labels = CallLabels("", "", "", "voice", "video", "calling", "", "", "", "sharing", "")
        val active = call().copy(phase = CallBook.Phase.ACTIVE)
        assertEquals("voice", ongoingTextOf(active, labels, sharing = false))
        assertEquals("video", ongoingTextOf(active.copy(video = true), labels, sharing = false))
        assertEquals("calling", ongoingTextOf(active.copy(phase = CallBook.Phase.DIALING, video = true), labels, sharing = false))
        assertEquals("sharing", ongoingTextOf(active.copy(video = true), labels, sharing = true))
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
        assertFalse(atTheEar(listOf(answered), setOf(room), sharing = true))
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
    fun theServiceTakesUpWhatTheUserAllowedWhileItRan() {
        val answered = call(video = true).copy(phase = CallBook.Phase.ACTIVE)
        fun wanted(mayRecord: Boolean, mayFilm: Boolean) =
            serviceTypesOf(listOf(answered), visible = true, held = phone, mayRecord = mayRecord, mayFilm = mayFilm)
        assertTrue(serviceTypesOutdated(running = true, wanted(mayRecord = true, mayFilm = false), held = phone))
        assertTrue(
            serviceTypesOutdated(running = true, wanted(mayRecord = true, mayFilm = true), held = phone or microphone),
        )
        assertFalse(serviceTypesOutdated(running = true, wanted(mayRecord = false, mayFilm = false), held = phone))
        assertFalse(
            serviceTypesOutdated(
                running = true,
                wanted(mayRecord = true, mayFilm = true),
                held = phone or microphone or camera,
            ),
        )
        assertFalse(serviceTypesOutdated(running = false, wanted(mayRecord = true, mayFilm = true), held = 0))
    }

    private val screen = ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION

    @Test
    fun aCallThatSharesTheScreenHoldsItAlsoOutOfSight() {
        val answered = call().copy(phase = CallBook.Phase.ACTIVE)
        fun sharing(vararg calls: CallBook.Call, visible: Boolean) =
            serviceTypesOf(calls.toList(), visible, held = phone, mayRecord = true, mayFilm = true, sharing = true)
        assertEquals(phone or microphone or screen, sharing(answered, visible = true))
        assertEquals(phone or screen, sharing(answered, visible = false))
        assertEquals(phone, sharing(call(), visible = true))
        assertEquals(0, sharing(visible = true))
    }

    @Test
    fun aScreenAndroidRefusesCostsTheCallNothingElse() {
        assertEquals(
            listOf(phone or microphone or screen, phone or microphone, phone),
            serviceTypesToTry(phone or microphone or screen),
        )
        assertEquals(listOf(phone or microphone, phone), serviceTypesToTry(phone or microphone))
        assertEquals(listOf(phone), serviceTypesToTry(phone))
    }

    @Test
    fun aCaptureIsOverOnceItsDisplayIsOffOrGone() {
        val display = CapturedDisplay()
        assertFalse(display.over(3, null))
        display.added(3, CapturedDisplay.NAME)
        assertFalse(display.over(Display.DEFAULT_DISPLAY, Display.STATE_OFF))
        assertFalse(display.over(3, Display.STATE_ON))
        assertTrue(display.over(3, Display.STATE_OFF))
        assertTrue(display.over(3, null))
    }

    @Test
    fun aDisplayThatComesBeforeTheCapturesIsNotTakenForIt() {
        val display = CapturedDisplay()
        display.added(2, "HDMI Screen")
        display.added(3, null)
        display.added(4, CapturedDisplay.NAME)
        display.added(5, "Another app's")

        assertFalse(display.over(2, Display.STATE_OFF))
        assertFalse(display.over(2, null))
        assertFalse(display.over(3, null))
        assertFalse(display.over(5, null))
        assertTrue(display.over(4, Display.STATE_OFF))
        assertTrue(display.over(4, null))
    }

    @Test
    fun theStopButtonOfAShareStopsOnlyThatShare() {
        val shares = ShareRounds<String>("process")
        val first = shares.start("engine", 1)
        assertEquals(first, shares.of(first.token))
        assertTrue(shares.end(first))
        assertNull(shares.of(first.token))

        val second = shares.start("engine", 2)
        assertNull(shares.of(first.token))
        assertNull(shares.of(null))
        assertFalse(shares.end(first))
        assertEquals(second, shares.current)
        assertEquals(second, shares.of(second.token))
    }

    @Test
    fun sharesNumberedAlikeAreRoundsOfTheirOwn() {
        val shares = ShareRounds<String>("process")
        val first = shares.start("engine", 1)
        val restarted = shares.start("engine", 1)
        assertNotEquals(first.token, restarted.token)
        assertNull(shares.of(first.token))
        assertFalse(shares.end(first))
        assertEquals(restarted, shares.current)

        assertNotEquals(first.token, ShareRounds<String>("next process").start("engine", 1).token)
        val ofAnother = ShareRounds<String>("process").apply { start("engine", 1) }.start("engine", 2)
        assertNotEquals(restarted.token, ofAnother.token)
    }

    @Test
    fun aShareIsStoppedByTheEngineItIsOf() {
        val shares = ShareRounds<String>("process")
        val round = shares.start("engine", 1)
        assertNull(shares.of("another", 1))
        assertNull(shares.of("engine", 2))
        assertEquals(round, shares.of("engine", 1))
    }

    @Test
    fun aQuestionTheActivityCannotPutIsNotBegun() {
        val consent = ScreenConsent()
        assertFalse(consent.begin(1, resumed = false))
        assertNull(consent.over())
    }

    @Test
    fun aQuestionIsOverOnceForTheShareThatAsked() {
        val consent = ScreenConsent()
        assertNull(consent.over())
        assertTrue(consent.begin(1, resumed = true))
        assertEquals(1L, consent.over())
        assertNull(consent.over())

        assertTrue(consent.begin(2, resumed = true))
        assertTrue(consent.begin(3, resumed = true))
        assertEquals(3L, consent.over())

        assertTrue(consent.begin(4, resumed = true))
        assertFalse(consent.begin(5, resumed = false))
        assertNull(consent.over())
    }

    @Test
    fun withoutTheRightToTheFullScreenARingIsAHeadsUp() {
        val upsideDownCake = Build.VERSION_CODES.UPSIDE_DOWN_CAKE
        assertEquals(RingAlert.FULL_SCREEN, ringAlertOf(upsideDownCake - 1) { false })
        assertEquals(RingAlert.FULL_SCREEN, ringAlertOf(upsideDownCake) { true })
        assertEquals(RingAlert.HEADS_UP, ringAlertOf(upsideDownCake) { false })
    }
}
