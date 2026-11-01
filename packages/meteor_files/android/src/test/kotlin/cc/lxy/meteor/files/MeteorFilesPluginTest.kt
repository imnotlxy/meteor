package cc.lxy.meteor.files

import android.app.Activity
import android.content.Intent
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import java.io.File
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Before
import org.junit.Test

class MeteorFilesPluginTest {
    private lateinit var source: File

    @Before
    fun createSource() {
        source = File.createTempFile("meteor_files", ".txt")
    }

    @After
    fun deleteSource() {
        source.delete()
    }

    @Test
    fun permanentDetachFailsThePendingExportOnce() {
        val plugin = MeteorFilesPlugin()
        val binding = FakeBinding()
        plugin.onAttachedToActivity(binding)
        val result = RecordingResult()
        plugin.onMethodCall(exportCall(), result)

        plugin.onDetachedFromActivity()
        plugin.onDetachedFromActivity()

        assertEquals(listOf("error:export_failed"), result.outcomes)
        assertEquals(emptyList<PluginRegistry.ActivityResultListener>(), binding.listeners)
    }

    @Test
    fun exportAfterPermanentDetachIsNotBlocked() {
        val plugin = MeteorFilesPlugin()
        plugin.onAttachedToActivity(FakeBinding())
        plugin.onMethodCall(exportCall(), RecordingResult())
        plugin.onDetachedFromActivity()

        val binding = FakeBinding()
        plugin.onAttachedToActivity(binding)
        val result = RecordingResult()
        plugin.onMethodCall(exportCall(), result)

        assertEquals(1, binding.activity.startedRequests.size)
        assertEquals(emptyList<String>(), result.outcomes)
    }

    @Test
    fun configurationChangeKeepsThePendingExport() {
        val plugin = MeteorFilesPlugin()
        val before = FakeBinding()
        plugin.onAttachedToActivity(before)
        val result = RecordingResult()
        plugin.onMethodCall(exportCall(), result)
        val requestCode = before.activity.startedRequests.single()

        plugin.onDetachedFromActivityForConfigChanges()
        assertEquals(emptyList<String>(), result.outcomes)
        assertEquals(emptyList<PluginRegistry.ActivityResultListener>(), before.listeners)

        val after = FakeBinding()
        plugin.onReattachedToActivityForConfigChanges(after)
        val handled = after.listeners.single()
            .onActivityResult(requestCode, Activity.RESULT_CANCELED, null)

        assertEquals(true, handled)
        assertEquals(listOf("success:false"), result.outcomes)
        plugin.onDetachedFromActivity()
        assertEquals(listOf("success:false"), result.outcomes)
    }

    private fun exportCall() = MethodCall(
        "exportFile",
        mapOf(
            "sourcePath" to source.path,
            "fileName" to "note.txt",
            "mimeType" to "text/plain",
        ),
    )
}

private class RecordingResult : MethodChannel.Result {
    val outcomes = mutableListOf<String>()

    override fun success(result: Any?) {
        outcomes.add("success:$result")
    }

    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
        outcomes.add("error:$errorCode")
    }

    override fun notImplemented() {
        outcomes.add("notImplemented")
    }
}

private class RecordingActivity : Activity() {
    val startedRequests = mutableListOf<Int>()

    @Deprecated("Matches the overridden platform method")
    override fun startActivityForResult(intent: Intent, requestCode: Int) {
        startedRequests.add(requestCode)
    }
}

private class FakeBinding : ActivityPluginBinding {
    val activity = RecordingActivity()
    val listeners = mutableListOf<PluginRegistry.ActivityResultListener>()

    override fun getActivity(): Activity = activity

    override fun getLifecycle(): Any = Unit

    override fun addActivityResultListener(listener: PluginRegistry.ActivityResultListener) {
        listeners.add(listener)
    }

    override fun removeActivityResultListener(listener: PluginRegistry.ActivityResultListener) {
        listeners.remove(listener)
    }

    override fun addRequestPermissionsResultListener(
        listener: PluginRegistry.RequestPermissionsResultListener,
    ) = Unit

    override fun removeRequestPermissionsResultListener(
        listener: PluginRegistry.RequestPermissionsResultListener,
    ) = Unit

    override fun addOnNewIntentListener(listener: PluginRegistry.NewIntentListener) = Unit

    override fun removeOnNewIntentListener(listener: PluginRegistry.NewIntentListener) = Unit

    override fun addOnUserLeaveHintListener(listener: PluginRegistry.UserLeaveHintListener) = Unit

    override fun removeOnUserLeaveHintListener(listener: PluginRegistry.UserLeaveHintListener) = Unit

    override fun addOnWindowFocusChangedListener(
        listener: PluginRegistry.WindowFocusChangedListener,
    ) = Unit

    override fun removeOnWindowFocusChangedListener(
        listener: PluginRegistry.WindowFocusChangedListener,
    ) = Unit

    override fun addOnSaveStateListener(
        listener: ActivityPluginBinding.OnSaveInstanceStateListener,
    ) = Unit

    override fun removeOnSaveStateListener(
        listener: ActivityPluginBinding.OnSaveInstanceStateListener,
    ) = Unit
}
