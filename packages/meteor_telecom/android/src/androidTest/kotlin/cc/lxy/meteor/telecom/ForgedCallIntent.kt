package cc.lxy.meteor.telecom

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Intent
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.Assume.assumeNotNull
import org.junit.Test
import org.junit.runner.RunWith

/**
 * Starts an installed Meteor as another app would, asking it to answer or
 * show a call and carrying a pending intent of its own made just like
 * Meteor's proof of origin. Only run by hand, against a device where a call
 * rings, as `am instrument -e forgePackage <package> -e forgeAction <action>
 * -e forgeRoom <room> -e forgeAccount <account> -e forgeEvent <event>`;
 * whether Meteor answered or lit up the screen is for the device to tell.
 */
@RunWith(AndroidJUnit4::class)
class ForgedCallIntent {
    @Test
    fun startMeteorWithAForgedOrigin() {
        val arguments = InstrumentationRegistry.getArguments()
        val target = arguments.getString("forgePackage")
        assumeNotNull(target)
        val context = InstrumentationRegistry.getInstrumentation().context
        val proof = PendingIntent.getBroadcast(
            context,
            0,
            Intent("cc.lxy.meteor.telecom.ORIGIN")
                .setComponent(ComponentName(target!!, CallActionReceiver::class.java.name)),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val action = "cc.lxy.meteor.telecom." + (arguments.getString("forgeAction") ?: "ANSWER")
        val forged = Intent(Intent.ACTION_MAIN)
            .addCategory(Intent.CATEGORY_LAUNCHER)
            .setComponent(ComponentName(target, "cc.lxy.meteor.MainActivity"))
            .putExtra("cc.lxy.meteor.telecom.ACTION", action)
            .putExtra(CallNotifications.EXTRA_ORIGIN, proof)
            .putExtra("cc.lxy.meteor.telecom.CALL.roomId", arguments.getString("forgeRoom"))
            .putExtra("cc.lxy.meteor.telecom.CALL.accountId", arguments.getString("forgeAccount"))
            .putExtra("cc.lxy.meteor.telecom.CALL.eventId", arguments.getString("forgeEvent"))
            .putExtra("cc.lxy.meteor.telecom.CALL.name", "Forged")
            .putExtra("cc.lxy.meteor.telecom.CALL.expiresAtMillis", System.currentTimeMillis() + 60_000)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP or Intent.FLAG_ACTIVITY_SINGLE_TOP)
        context.startActivity(forged)
    }
}
