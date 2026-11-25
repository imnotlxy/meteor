package cc.lxy.meteor.telecom

import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Parcel
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Whether the main activity tells Meteor's own call intents from others,
 * which takes the system's records of pending intents.
 */
@RunWith(AndroidJUnit4::class)
class CallOriginTest {
    private val context: Context = InstrumentationRegistry.getInstrumentation().targetContext

    private fun ringing(expiresAtMillis: Long) = CallBook.Call(
        roomId = "!room",
        accountId = "me",
        eventId = "\$ring",
        callerId = "@alice",
        name = "Alice",
        direction = CallBook.Direction.INCOMING,
        phase = CallBook.Phase.RINGING,
        video = false,
        expiresAtMillis = expiresAtMillis,
    )

    private val call = ringing(System.currentTimeMillis() + 60_000)

    /** [intent] as the activity gets it, out of the system. */
    private fun delivered(intent: Intent): Intent {
        val parcel = Parcel.obtain()
        try {
            intent.writeToParcel(parcel, 0)
            parcel.setDataPosition(0)
            return Intent.CREATOR.createFromParcel(parcel)
        } finally {
            parcel.recycle()
        }
    }

    private fun showing(action: String, shown: CallBook.Call = call) =
        CallNotifications.showing(context, shown, action)

    private fun broadcastOf(action: String, requestCode: Int = 0): PendingIntent = PendingIntent.getBroadcast(
        context,
        requestCode,
        Intent(context, CallActionReceiver::class.java).setAction(action),
        PendingIntent.FLAG_IMMUTABLE,
    )

    @Test
    fun anIntentMeteorMadeAsksWhatItCarries() {
        for (action in listOf(
            CallNotifications.ACTION_ANSWER,
            CallNotifications.ACTION_SHOW_RING,
            CallNotifications.ACTION_SHOW_CALL,
        )) {
            assertEquals(CallRequest(action, call), CallNotifications.requestOf(context, delivered(showing(action))))
        }
    }

    @Test
    fun anotherPendingIntentOfTheSamePackageProvesNothing() {
        val others = listOf(
            broadcastOf("cc.lxy.meteor.telecom.OTHER"),
            broadcastOf("cc.lxy.meteor.telecom.ORIGIN", requestCode = 1),
        )
        for (other in others) {
            val forged = showing(CallNotifications.ACTION_ANSWER).putExtra(CallNotifications.EXTRA_ORIGIN, other)
            assertNull(CallNotifications.requestOf(context, delivered(forged)))
        }
    }

    @Test
    fun anIntentWithoutOriginAsksNothing() {
        val bare = showing(CallNotifications.ACTION_ANSWER).apply { removeExtra(CallNotifications.EXTRA_ORIGIN) }
        assertNull(CallNotifications.requestOf(context, delivered(bare)))
    }

    @Test
    fun somethingElseUnderTheOriginAsksNothing() {
        val forged = showing(CallNotifications.ACTION_ANSWER)
            .putExtra(CallNotifications.EXTRA_ORIGIN, Uri.parse("https://example.org"))
        assertNull(CallNotifications.requestOf(context, delivered(forged)))
    }

    @Test
    fun anIntentOfARingThatRanOutShowsNothingAlsoWhenTheActivityStartsWithItAgain() {
        val original = showing(CallNotifications.ACTION_SHOW_RING, ringing(System.currentTimeMillis() - 1))
        // The system keeps the intent an activity started with, and hands it
        // to the activity it recreates for a process started anew.
        assertNull(CallNotifications.admit(context, delivered(original)) { null })
        assertNull(CallNotifications.admit(context, delivered(original)) { null })
    }

    @Test
    fun anIntentOfACallOverShowsNothing() {
        val original = showing(CallNotifications.ACTION_SHOW_CALL)
        assertNull(CallNotifications.admit(context, delivered(original)) { null })
    }

    @Test
    fun anIntentOfACallGoingOnIsAdmittedOnce() {
        val intent = delivered(showing(CallNotifications.ACTION_ANSWER))
        assertNotNull(CallNotifications.admit(context, intent) { null })
        assertNull(CallNotifications.admit(context, intent) { null })
    }
}
