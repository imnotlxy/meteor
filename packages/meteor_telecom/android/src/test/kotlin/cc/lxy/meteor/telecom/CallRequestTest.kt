package cc.lxy.meteor.telecom

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CallRequestTest {
    private val call = CallBook.Call(
        roomId = "!room",
        accountId = "me",
        eventId = "\$ring",
        callerId = "@alice",
        name = "Alice",
        direction = CallBook.Direction.INCOMING,
        phase = CallBook.Phase.RINGING,
        video = false,
        expiresAtMillis = 90_000,
    )

    private val actions = listOf(
        CallNotifications.ACTION_ANSWER,
        CallNotifications.ACTION_SHOW_RING,
        CallNotifications.ACTION_SHOW_CALL,
    )

    @Test
    fun anIntentMeteorMadeAsksWhatItCarries() {
        for (action in actions) {
            assertEquals(CallRequest(action, call), CallRequest.of(action, call, madeHere = true))
        }
    }

    @Test
    fun anIntentAnotherAppMadeAsksNothing() {
        for (action in actions) {
            assertNull(CallRequest.of(action, call, madeHere = false))
        }
    }

    @Test
    fun anIntentOfMeteorWithoutCallOrKnownActionAsksNothing() {
        assertNull(CallRequest.of(CallNotifications.ACTION_ANSWER, null, madeHere = true))
        assertNull(CallRequest.of(CallNotifications.ACTION_DECLINE, call, madeHere = true))
        assertNull(CallRequest.of(null, call, madeHere = true))
    }

    @Test
    fun aRingStillCountedGoesOnWithoutTheProcessKnowingIt() {
        for (action in listOf(CallNotifications.ACTION_ANSWER, CallNotifications.ACTION_SHOW_RING)) {
            assertTrue(CallRequest(action, call).goesOn(known = null, now = 89_999))
        }
    }

    @Test
    fun aRingThatRanOutAndIsUnknownHereIsOver() {
        for (action in actions) {
            assertFalse(CallRequest(action, call).goesOn(known = null, now = 90_000))
        }
    }

    @Test
    fun anOngoingCallGoesOnOnlyWhileTheProcessHasIt() {
        val request = CallRequest(CallNotifications.ACTION_SHOW_CALL, call)
        assertFalse(request.goesOn(known = null, now = 0))
        assertTrue(request.goesOn(known = call.copy(phase = CallBook.Phase.ACTIVE), now = 90_000))
    }

    @Test
    fun aCallTheProcessHasGoesOnWhateverTheIntentSays() {
        for (action in actions) {
            assertTrue(CallRequest(action, call).goesOn(known = call, now = 90_000))
        }
    }
}
