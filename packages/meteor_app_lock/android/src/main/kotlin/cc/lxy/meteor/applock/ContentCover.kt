package cc.lxy.meteor.applock

/**
 * Whether the activity is covered. When it comes back, Android shows the
 * picture Flutter drew last until Flutter draws again, which is what the app
 * showed before it was locked. So the cover goes on when the activity leaves
 * the screen, and comes off only when Flutter says that what it has drawn
 * since may be seen. Flutter says so some frames after it came back, by when
 * the activity may have left and come back once more, so every covering has
 * a number and only the latest one's comes off.
 */
internal class ContentCover {
    var isCovering = false
        private set
    private var isEnabled = false
    private var isOnScreen = false
    private var covering = 0

    fun setEnabled(enabled: Boolean) {
        isEnabled = enabled
        if (!enabled) isCovering = false
    }

    /** The number of the covering this began, for Flutter to say back. */
    fun leftScreen(): Int? {
        isOnScreen = false
        if (!isEnabled) return null
        isCovering = true
        covering += 1
        return covering
    }

    fun cameBack() {
        isOnScreen = true
    }

    /** Flutter said so while away: it has not drawn for this return yet. */
    fun showContent(covering: Int?) {
        if (isOnScreen && covering == this.covering) isCovering = false
    }
}
