package cc.lxy.meteor.applock

/**
 * Whether the activity is covered. When it comes back, Android shows the
 * picture Flutter drew last until Flutter draws again, which is what the app
 * showed before it was locked. So the cover goes on when the activity leaves
 * the screen, and comes off only when Flutter says that what it has drawn
 * since may be seen.
 */
internal class ContentCover {
    var isCovering = false
        private set
    private var isEnabled = false
    private var isOnScreen = false

    fun setEnabled(enabled: Boolean) {
        isEnabled = enabled
        if (!enabled) isCovering = false
    }

    fun leftScreen() {
        isOnScreen = false
        if (isEnabled) isCovering = true
    }

    fun cameBack() {
        isOnScreen = true
    }

    /** Flutter said so while away: it has not drawn for this return yet. */
    fun showContent() {
        if (isOnScreen) isCovering = false
    }
}
