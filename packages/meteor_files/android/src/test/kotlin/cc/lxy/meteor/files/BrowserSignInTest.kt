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

    @Test
    fun onlyWebAddressesAreOpened() {
        assertEquals(true, BrowserSignIn.isWebAddress("https://example.org/authorize"))
        assertEquals(true, BrowserSignIn.isWebAddress("http://localhost:8080/authorize"))
        assertEquals(false, BrowserSignIn.isWebAddress("intent://example.org#Intent;end"))
        assertEquals(false, BrowserSignIn.isWebAddress("file:///data/data/x"))
    }
}
