package cc.lxy.meteor.media

import android.content.ContentResolver
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Test

class MeteorMediaChannelsTest {
    @Test
    fun videoReadsWithoutBothPathsAreRejected() {
        val reader = VideoMetadataReader()
        val outcomes = listOf(
            mapOf("path" to "/videos/clip.mp4"),
            mapOf("thumbnailPath" to "/tmp/frame.jpg"),
            null,
        ).map { arguments ->
            RecordingResult().also { reader.onMethodCall(MethodCall("readVideo", arguments), it) }
                .outcomes
                .single()
        }
        reader.close()

        assertEquals(List(3) { "error:invalid_video" }, outcomes)
    }

    @Test
    fun imagesSavedWithoutBytesAreRejected() {
        val saver = ImageSaver(object : ContentResolver(null) {})
        val outcomes = listOf("not bytes", null).map { arguments ->
            RecordingResult().also { saver.onMethodCall(MethodCall("savePngToGallery", arguments), it) }
                .outcomes
                .single()
        }

        assertEquals(List(2) { "error:invalid_image" }, outcomes)
    }

    @Test
    fun unknownMethodsAreNotImplemented() {
        val reader = VideoMetadataReader()
        val readerResult = RecordingResult()
        reader.onMethodCall(MethodCall("probe", null), readerResult)
        reader.close()
        val saverResult = RecordingResult()
        ImageSaver(object : ContentResolver(null) {})
            .onMethodCall(MethodCall("saveJpeg", ByteArray(1)), saverResult)

        assertEquals(listOf("notImplemented"), readerResult.outcomes)
        assertEquals(listOf("notImplemented"), saverResult.outcomes)
    }
}

private class RecordingResult : MethodChannel.Result {
    val outcomes = mutableListOf<String>()

    override fun success(result: Any?) {
        outcomes.add("success")
    }

    override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
        outcomes.add("error:$errorCode")
    }

    override fun notImplemented() {
        outcomes.add("notImplemented")
    }
}
