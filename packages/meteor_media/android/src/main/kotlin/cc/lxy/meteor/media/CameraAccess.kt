package cc.lxy.meteor.media

/**
 * Asks the user for the camera once for everyone waiting, and tells a
 * refusal the system would ask about again from one only its settings can
 * undo.
 */
internal class CameraAccess(private val host: Host) {
    interface Host {
        fun hasCamera(): Boolean

        fun isGranted(): Boolean

        /** False when there is no activity to ask from. */
        fun request(): Boolean

        /**
         * Whether the system would show its prompt again. It says no before
         * the first prompt as well, so it only means something after a
         * refusal.
         */
        fun wouldAskAgain(): Boolean
    }

    sealed interface Outcome {
        data object Granted : Outcome

        data class Refused(val problem: QrCameraProblem, val askInSettings: Boolean = false) : Outcome
    }

    private val waiting = mutableListOf<(Outcome) -> Unit>()

    fun ask(done: (Outcome) -> Unit) {
        if (!host.hasCamera()) {
            done(Outcome.Refused(QrCameraProblem.NO_CAMERA))
            return
        }
        if (host.isGranted()) {
            done(Outcome.Granted)
            return
        }
        waiting += done
        if (waiting.size == 1 && !host.request()) {
            answer(Outcome.Refused(QrCameraProblem.UNAVAILABLE))
        }
    }

    /** The system's prompt closed, whichever way. */
    fun answered() {
        if (waiting.isEmpty()) {
            return
        }
        answer(
            if (host.isGranted()) {
                Outcome.Granted
            } else {
                Outcome.Refused(QrCameraProblem.PERMISSION_DENIED, askInSettings = !host.wouldAskAgain())
            },
        )
    }

    fun activityGone() = answer(Outcome.Refused(QrCameraProblem.UNAVAILABLE))

    private fun answer(outcome: Outcome) {
        val answered = waiting.toList()
        waiting.clear()
        answered.forEach { it(outcome) }
    }
}
