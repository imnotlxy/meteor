package cc.lxy.meteor.media

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel

/**
 * Registers the `cc.lxy.meteor/video_metadata` and `cc.lxy.meteor/image_saver`
 * channels. The camera is image_picker's on Android, so there is no
 * `cc.lxy.meteor/camera`.
 */
class MeteorMediaPlugin : FlutterPlugin {
    private var videoMetadataChannel: MethodChannel? = null
    private var videoMetadataReader: VideoMetadataReader? = null
    private var imageSaverChannel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val reader = VideoMetadataReader()
        videoMetadataReader = reader
        videoMetadataChannel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/video_metadata").also {
            it.setMethodCallHandler(reader)
        }
        imageSaverChannel = MethodChannel(binding.binaryMessenger, "cc.lxy.meteor/image_saver").also {
            it.setMethodCallHandler(ImageSaver(binding.applicationContext.contentResolver))
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        videoMetadataChannel?.setMethodCallHandler(null)
        videoMetadataChannel = null
        videoMetadataReader?.close()
        videoMetadataReader = null
        imageSaverChannel?.setMethodCallHandler(null)
        imageSaverChannel = null
    }
}
