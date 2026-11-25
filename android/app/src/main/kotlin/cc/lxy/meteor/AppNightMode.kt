package cc.lxy.meteor

import android.app.UiModeManager
import android.content.Context
import android.os.Build
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Gives the app the night mode of the theme mode chosen in it, which Dart
 * reports on the `cc.lxy.meteor/night_mode` channel.
 *
 * When Meteor comes back to an intent other than the launcher's, such as a
 * notification's, Android must not show the task's last frame and shows a
 * splash screen of the activity's manifest theme until Flutter has drawn.
 * That theme resolves in the app's night mode, which otherwise follows the
 * system even where the app is set to light or dark.
 */
class AppNightMode(private val context: Context) {
    fun attach(engine: FlutterEngine) {
        MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "set" -> {
                    val mode = applicationNightMode(call.arguments as? String)
                    if (mode == null) {
                        result.error("bad_args", "unknown theme mode ${call.arguments}", null)
                        return@setMethodCallHandler
                    }
                    set(mode)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    // A failed call reaches Dart as an error through the channel and leaves
    // [applied] as it was, so the next report of the mode sets it again.
    private fun set(mode: Int) {
        if (!needsApplicationNightMode(Build.VERSION.SDK_INT, mode, applied)) {
            return
        }
        context.getSystemService(UiModeManager::class.java).setApplicationNightMode(mode)
        applied = mode
    }

    private companion object {
        const val CHANNEL = "cc.lxy.meteor/night_mode"

        // The system keeps the mode, so a process sets it only when Dart
        // reports a mode other than the one it set last.
        var applied: Int? = null
    }
}

/**
 * Whether the system has to be given [mode] as the app's night mode, where it
 * has one (API 31) and was given [applied] last.
 */
fun needsApplicationNightMode(sdkInt: Int, mode: Int, applied: Int?): Boolean =
    sdkInt >= Build.VERSION_CODES.S && mode != applied

/** The app's night mode for Dart's `ThemeMode` [name]. */
fun applicationNightMode(name: String?): Int? = when (name) {
    // The app's own night mode then follows the system's.
    "system" -> UiModeManager.MODE_NIGHT_AUTO
    "light" -> UiModeManager.MODE_NIGHT_NO
    "dark" -> UiModeManager.MODE_NIGHT_YES
    else -> null
}
