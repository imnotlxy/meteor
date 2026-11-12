package cc.lxy.meteor.files

import android.app.Activity
import org.junit.Assert.assertEquals
import org.junit.Test

class BrowserSignInTest {
    private val callback = "com.github.imnotlxy.meteor:/login/callback?state=s&code=c"

    @Test
    fun theFirstTimeInFrontOpensTheBrowser() {
        assertEquals(
            SignInStep.OpenBrowser,
            nextSignInStep(callback = null, browserOpened = false),
        )
    }

    @Test
    fun comingToTheFrontAgainWithoutARedirectGivesUp() {
        assertEquals(
            SignInStep.GiveUp,
            nextSignInStep(callback = null, browserOpened = true),
        )
    }

    @Test
    fun aRedirectComesBackWhetherOrNotThisInstanceOpenedTheBrowser() {
        for (browserOpened in listOf(true, false)) {
            assertEquals(
                SignInStep.ComeBack(callback),
                nextSignInStep(callback, browserOpened = browserOpened),
            )
        }
    }

    @Test
    fun closingGivesUpEvenWithARedirectAtHand() {
        for (browserOpened in listOf(true, false)) {
            assertEquals(
                SignInStep.GiveUp,
                nextSignInStep(callback, browserOpened = browserOpened, closing = true),
            )
        }
    }

    @Test
    fun theOutcomeTellsARedirectFromAClosedPageAndAMissingBrowser() {
        assertEquals(
            SignInOutcome.CameBack(callback),
            signInOutcome(Activity.RESULT_OK, callback),
        )
        assertEquals(SignInOutcome.Closed, signInOutcome(Activity.RESULT_CANCELED, null))
        assertEquals(SignInOutcome.Closed, signInOutcome(Activity.RESULT_CANCELED, callback))
        assertEquals(SignInOutcome.Closed, signInOutcome(Activity.RESULT_OK, null))
        assertEquals(
            SignInOutcome.NoBrowser,
            signInOutcome(BrowserSignInActivity.RESULT_NO_BROWSER, null),
        )
    }

    private val view = "android.intent.action.VIEW"
    private val redirectUri = "com.github.imnotlxy.meteor:/login/callback"
    private val expected = ExpectedRedirect(redirectUri, state = "state-b")
    private val redirectOfB = "$redirectUri?state=state-b&code=c"

    private fun waitingForB() = RedirectWait().apply { open(expected) }

    @Test
    fun theRedirectOfTheOpenSignInIsTaken() {
        assertEquals(RedirectFate.TAKEN, waitingForB().take(view, redirectOfB))
        assertEquals(
            RedirectFate.TAKEN,
            waitingForB().take(view, "$redirectUri?error=access_denied&state=state-b"),
        )
    }

    @Test
    fun anEmptyFragmentAtTheEndIsStillTheRedirect() {
        assertEquals(RedirectFate.TAKEN, waitingForB().take(view, "$redirectOfB#"))
    }

    @Test
    fun theRedirectOfAnEarlierSignInLeavesTheOpenOneWaiting() {
        val wait = waitingForB()

        assertEquals(RedirectFate.DROPPED, wait.take(view, "$redirectUri?state=state-a&code=c"))
        assertEquals(RedirectFate.TAKEN, wait.take(view, redirectOfB))
    }

    @Test
    fun aRedirectIsTakenOnce() {
        val wait = waitingForB()

        assertEquals(RedirectFate.TAKEN, wait.take(view, redirectOfB))
        assertEquals(RedirectFate.DROPPED, wait.take(view, redirectOfB))
    }

    @Test
    fun anythingButTheExpectedAddressIsDropped() {
        val others = listOf(
            "org.example.other:/login/callback?state=state-b&code=c",
            "https://login/callback?state=state-b&code=c",
            "com.github.imnotlxy.meteor:/login/elsewhere?state=state-b&code=c",
            "com.github.imnotlxy.meteor:/login/callback/more?state=state-b&code=c",
            "com.github.imnotlxy.meteor://host/login/callback?state=state-b&code=c",
            "com.github.imnotlxy.meteor:login/callback?state=state-b&code=c",
            "com.github.imnotlxy.meteor:/login/callback?state=state-a&code=c",
            "com.github.imnotlxy.meteor:/login/callback?state=state-b&state=state-a",
            "com.github.imnotlxy.meteor:/login/callback?state=state-bb&code=c",
            "com.github.imnotlxy.meteor:/login/callback?code=c",
            "com.github.imnotlxy.meteor:/login/callback?code=c#state=state-b",
            "com.github.imnotlxy.meteor:/login/callback?state=state-b&code=c#more",
            "com.github.imnotlxy.meteor:/login/callback",
            "not an address",
        )
        for (other in others) {
            val wait = waitingForB()
            assertEquals(other, RedirectFate.DROPPED, wait.take(view, other))
            assertEquals(other, RedirectFate.TAKEN, wait.take(view, redirectOfB))
        }
        assertEquals(RedirectFate.DROPPED, waitingForB().take(view, null))
    }

    @Test
    fun onlyAViewIsARedirect() {
        for (action in listOf(null, "android.intent.action.MAIN", "android.intent.action.SEND")) {
            val wait = waitingForB()
            assertEquals(RedirectFate.DROPPED, wait.take(action, redirectOfB))
            assertEquals(RedirectFate.TAKEN, wait.take(view, redirectOfB))
        }
    }

    @Test
    fun aSignInThatComesBackAnotherWayTakesNoRedirect() {
        val wait = RedirectWait().apply { open(expected = null) }

        assertEquals(RedirectFate.DROPPED, wait.take(view, redirectOfB))
    }

    @Test
    fun withNoSignInOpenNobodyWaits() {
        val wait = RedirectWait()
        assertEquals(RedirectFate.NOBODY_WAITS, wait.take(view, redirectOfB))

        wait.open(expected)
        wait.close()
        assertEquals(RedirectFate.NOBODY_WAITS, wait.take(view, redirectOfB))
    }

    @Test
    fun aSignInComesBackToTheSchemeOrIsKeptRunningForNeverBothOrNeither() {
        assertEquals(
            SignInWayBack.ToScheme(expected),
            wayBackOf(redirectUri, "state-b", noticeChannel = null, noticeTitle = null),
        )
        assertEquals(
            SignInWayBack.ToTheApp(SignInNotice("Sign-in", "Waiting")),
            wayBackOf(null, null, noticeChannel = "Sign-in", noticeTitle = "Waiting"),
        )
        assertEquals(null, wayBackOf(null, null, noticeChannel = null, noticeTitle = null))
        assertEquals(null, wayBackOf(null, null, noticeChannel = "Sign-in", noticeTitle = null))
        assertEquals(null, wayBackOf(redirectUri, null, noticeChannel = null, noticeTitle = null))
        assertEquals(null, wayBackOf(null, "state-b", "Sign-in", "Waiting"))
        assertEquals(null, wayBackOf(redirectUri, null, "Sign-in", "Waiting"))
    }

    @Test
    fun theServiceNamesItsTypeWhereAndroidAsksForOne() {
        assertEquals(0, signInServiceType(33))
        assertEquals(0x40000000, signInServiceType(34))
        assertEquals(0x40000000, signInServiceType(36))
    }

    @Test
    fun onlyWebAddressesAreOpened() {
        assertEquals(true, BrowserSignIn.isWebAddress("https://example.org/authorize"))
        assertEquals(true, BrowserSignIn.isWebAddress("http://localhost:8080/authorize"))
        assertEquals(false, BrowserSignIn.isWebAddress("intent://example.org#Intent;end"))
        assertEquals(false, BrowserSignIn.isWebAddress("file:///data/data/x"))
    }
}
