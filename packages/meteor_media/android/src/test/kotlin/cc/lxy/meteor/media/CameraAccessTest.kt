package cc.lxy.meteor.media

import cc.lxy.meteor.media.CameraAccess.Outcome
import org.junit.Assert.assertEquals
import org.junit.Test

class CameraAccessTest {
    private class Device(
        val camera: Boolean = true,
        var granted: Boolean = false,
        val activity: Boolean = true,
        val asksAgain: Boolean = false,
    ) : CameraAccess.Host {
        var prompts = 0

        override fun hasCamera() = camera

        override fun isGranted() = granted

        override fun request(): Boolean {
            if (activity) prompts++
            return activity
        }

        override fun wouldAskAgain() = asksAgain
    }

    private val outcomes = mutableListOf<Outcome>()

    @Test
    fun aDeviceWithoutCamerasIsNotAskedAbout() {
        val device = Device(camera = false)

        CameraAccess(device).ask(outcomes::add)

        assertEquals(listOf<Outcome>(Outcome.Refused(QrCameraProblem.NO_CAMERA)), outcomes)
        assertEquals(0, device.prompts)
    }

    @Test
    fun accessAlreadyGrantedNeedsNoPrompt() {
        val device = Device(granted = true)

        CameraAccess(device).ask(outcomes::add)

        assertEquals(listOf<Outcome>(Outcome.Granted), outcomes)
        assertEquals(0, device.prompts)
    }

    @Test
    fun everyoneWaitingSharesOnePrompt() {
        val device = Device()
        val access = CameraAccess(device)
        access.ask(outcomes::add)
        access.ask(outcomes::add)
        assertEquals(1, device.prompts)
        assertEquals(emptyList<Outcome>(), outcomes)

        device.granted = true
        access.answered()
        access.answered()

        assertEquals(listOf<Outcome>(Outcome.Granted, Outcome.Granted), outcomes)
    }

    @Test
    fun aRefusalTheSystemAsksAboutAgainNeedsNoSettings() {
        val device = Device(asksAgain = true)
        val access = CameraAccess(device)
        access.ask(outcomes::add)

        access.answered()

        assertEquals(
            listOf<Outcome>(Outcome.Refused(QrCameraProblem.PERMISSION_DENIED, askInSettings = false)),
            outcomes,
        )
    }

    @Test
    fun aRefusalForGoodPointsToTheSettings() {
        val device = Device(asksAgain = false)
        val access = CameraAccess(device)
        access.ask(outcomes::add)

        access.answered()

        assertEquals(
            listOf<Outcome>(Outcome.Refused(QrCameraProblem.PERMISSION_DENIED, askInSettings = true)),
            outcomes,
        )
    }

    @Test
    fun askingAfterARefusalPromptsAgain() {
        val device = Device(asksAgain = true)
        val access = CameraAccess(device)
        access.ask(outcomes::add)
        access.answered()

        access.ask(outcomes::add)

        assertEquals(2, device.prompts)
    }

    @Test
    fun withoutAnActivityThereIsNobodyToAsk() {
        val device = Device(activity = false)

        CameraAccess(device).ask(outcomes::add)

        assertEquals(listOf<Outcome>(Outcome.Refused(QrCameraProblem.UNAVAILABLE)), outcomes)
    }

    @Test
    fun anActivityLeavingAnswersThoseWaiting() {
        val access = CameraAccess(Device())
        access.ask(outcomes::add)

        access.activityGone()
        access.activityGone()

        assertEquals(listOf<Outcome>(Outcome.Refused(QrCameraProblem.UNAVAILABLE)), outcomes)
    }
}
