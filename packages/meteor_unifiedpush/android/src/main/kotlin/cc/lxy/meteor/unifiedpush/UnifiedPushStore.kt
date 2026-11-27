package cc.lxy.meteor.unifiedpush

import android.content.Context
import android.content.SharedPreferences

/**
 * What the app keeps of its UnifiedPush registration besides the connector
 * library's own store: the distributor the user chose, which the library
 * forgets on unregistering, the endpoint, which it does not keep, and the
 * background handler.
 */
internal class UnifiedPushStore(context: Context) {
    private val preferences: SharedPreferences =
        context.applicationContext.getSharedPreferences(NAME, Context.MODE_PRIVATE)

    var distributor: String?
        get() = preferences.getString(DISTRIBUTOR, null)
        set(value) = preferences.edit().putString(DISTRIBUTOR, value).apply()

    var endpoint: String?
        get() = preferences.getString(ENDPOINT, null)
        set(value) {
            // Written at once: the process may end right after a broadcast.
            preferences.edit().putString(ENDPOINT, value).commit()
        }

    /** The distributor ended the registration, or went: the app waits for a new choice. */
    var ended: Boolean
        get() = preferences.getBoolean(ENDED, false)
        set(value) {
            preferences.edit().putBoolean(ENDED, value).commit()
        }

    /** What the distributor ending the registration, or going, leaves. */
    fun end() {
        preferences.edit()
            .remove(DISTRIBUTOR)
            .remove(ENDPOINT)
            .putBoolean(ENDED, true)
            .commit()
    }

    var backgroundHandler: Long?
        get() = preferences.getLong(BACKGROUND_HANDLER, 0L).takeIf { it != 0L }
        set(value) = preferences.edit().putLong(BACKGROUND_HANDLER, value ?: 0L).apply()

    /** A new job id for each push, so that no push replaces a waiting one. */
    fun nextJobId(): Int = synchronized(JOB_ID_LOCK) {
        val id = preferences.getInt(JOB_ID, FIRST_JOB_ID)
        val next = if (id == Int.MAX_VALUE) FIRST_JOB_ID else id + 1
        preferences.edit().putInt(JOB_ID, next).commit()
        id
    }

    private companion object {
        const val NAME = "cc.lxy.meteor.unifiedpush"
        const val DISTRIBUTOR = "distributor"
        const val ENDPOINT = "endpoint"
        const val BACKGROUND_HANDLER = "backgroundHandler"
        const val JOB_ID = "jobId"
        const val ENDED = "ended"

        /** Each store is a new object, so the lock is one of the class's. */
        val JOB_ID_LOCK = Any()

        /** Above the ids other job services of the app may take. */
        const val FIRST_JOB_ID = 0x55500000
    }
}
